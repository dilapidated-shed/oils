module app;

import std.file : FileException, exists, read;
import std.exception : ErrnoException;
import std.stdio : File, stderr, stdin, stdout, writeln;
import std.string : fromStringz, indexOf, join, startsWith;
import std.path : baseName, buildPath;
import core.stdc.errno : ENOENT;
import core.stdc.locale : setlocale, LC_CTYPE, LC_COLLATE;
import core.sys.posix.pwd : getpwuid;
import core.sys.posix.unistd : getuid, isatty;

import yshd.expr : ParseError, evaluate;
import yshd.lexer : LexError;
import yshd.program : Errexit, InteractiveInputLine, ShellExit, commandDependencies, completeInteractiveLine,
    executeHeadlessProgram, executeInteractiveCommand, executeProgram, executeStartupProgram,
    parseProgram, renderInteractivePrompt, sourceTokenReport, syntaxTreeText;
import yshd.func_proc : ProcReturn;
import yshd.glob : globPaths;
import yshd.headless : runHeadless;
import yshd.job_terminal : JobTerminal;
import yshd.state : Memory, ReturnMode;
import yshd.options : ShellOptions;
import yshd.source_report : reportSourceError;
import yshd.crash_dump : CrashDump;
import yshd.help : HelpBuiltin, printHelpFlag;
import yshd.help_resources : ResourceError, ResourceLoader, defaultResourceLoader, resourcePathRepr;
import yshd.help_data : canonicalTopicMetadata;
import yshd.value : InterpreterFailure, UnsetVariableError, UsageError, YshError, repr;

private string versionDescription() {
    // core/pyutil.py:GetVersion ignores everything after the first line.
    enum sourceVersion = import("oils-version.txt");
    auto lineEnd = sourceVersion.indexOf('\n');
    auto referenceVersion = lineEnd < 0 ? sourceVersion : sourceVersion[0 .. lineEnd];
    return "Oils " ~ referenceVersion ~ "\t\thttps://oils.pub/\n\n" ~
        "Implementation: native D translation (partial)";
}

private int printVersion() {
    try {
        stdout.writeln(versionDescription());
        stdout.flush();
        return 0;
    } catch (ErrnoException error) {
        stderr.writeln("ysh-d: I/O error (version): ", error.msg);
        return 2;
    }
}

private void drainBufferedOutput(File output) {
    import core.stdc.stdio : clearerr;
    try { output.flush(); }
    catch (ErrnoException error) {
        // The reference keeps the tool's status when only the final stdout
        // drain fails. Prevent druntime's final fflush from changing it.
        clearerr(output.getFP());
    }
}

private int printHelp(string executablePath) {
    auto applet = baseName(executablePath);
    auto language = applet == "osh" || applet == "osh-d" ? "osh" : "ysh";
    try {
        printHelpFlag(defaultResourceLoader(executablePath), language ~ "-usage", stdout);
    } catch (ErrnoException error) {
        stderr.writeln("ysh-d: I/O error (main): ", error.msg);
        return 2;
    }
    drainBufferedOutput(stdout);
    return 0;
}

private int printEmbeddedFiles(ResourceLoader loader, const(string)[] paths, File output, File errors) {
    int status;
    foreach (path; paths) {
        string contents;
        try { contents = loader.get(path); }
        catch (ResourceError error) {
            errors.writeln("cat-em: ", resourcePathRepr(path), " not found");
            status = 1;
            continue;
        }
        output.write(contents, "\n");
    }
    return status;
}

private File startupDebugLog(string path, string[] args) {
    import core.sys.posix.fcntl : open, fcntl, F_DUPFD, F_SETFD, FD_CLOEXEC, O_CREAT, O_RDWR;
    import core.sys.posix.unistd : close, getpid;
    import std.conv : octal;
    import std.datetime : Clock;
    import std.string : replace, toStringz;
    import yshd.trace : encodedArgv;

    if (!path.length) return File.init;
    auto descriptor = open(path.toStringz(), O_CREAT | O_RDWR, octal!666);
    if (descriptor < 0) throw new ErrnoException("Couldn't open " ~ resourcePathRepr(path));
    scope (exit) close(descriptor);

    // Keep this stream out of the user's descriptor range, as in FdState.
    auto saved = fcntl(descriptor, F_DUPFD, 100);
    if (saved < 0) throw new ErrnoException("Couldn't save debug file descriptor");
    if (fcntl(saved, F_SETFD, FD_CLOEXEC) < 0) {
        auto error = new ErrnoException("Couldn't mark debug file descriptor close-on-exec");
        close(saved);
        throw error;
    }
    File output;
    try { output.fdopen(saved, "w"); }
    catch (Exception error) { close(saved); throw error; }
    auto stamp = Clock.currTime().toISOExtString()[0 .. 19].replace("T", " ");
    output.writeln(stamp, " [", getpid(), "] Oils started with argv ", encodedArgv(args));
    output.writeln("Writing logs to ", resourcePathRepr(path));
    output.flush();
    return output;
}

private Memory shellMemory(string executablePath, string argumentZero, string[] arguments,
        ShellOptions options = null) {
    // This is the applet selected at startup, independent of $0 and later
    // option-group changes. Capture roots/version before user source runs.
    auto applet = baseName(executablePath);
    auto language = applet == "osh" || applet == "osh-d" ? "osh" : "ysh";
    auto help = new HelpBuiltin(language, defaultResourceLoader(executablePath), canonicalTopicMetadata());
    auto mem = new Memory();
    mem.helpBuiltin = help;
    mem.options = options is null ? new ShellOptions(true) : options;
    const initYshGlobals = mem.options.get("init_ysh_globals");
    if (!initYshGlobals) mem.globalFrame.cells.remove("ARGV");
    mem.initializeShellEnvironment();
    mem.initializeDirectory();
    mem.initializeArguments(argumentZero, arguments, initYshGlobals);
    mem.trace.configureMetrics(mem.getEnv("OILS_TRACE_DIR"));
    auto crashDirectory = mem.getEnv("OILS_CRASH_DUMP_DIR");
    if (crashDirectory.length) mem.crashDump = new CrashDump(crashDirectory);
    return mem;
}

private struct StartupEval {
    string path;
    bool pureMode;
}

// A false result is terminal during startup. Only the main batch runs EXIT
// handlers, including handlers installed by a successful startup file.
private bool runStartupFiles(Memory mem, StartupEval[] files, out int status) {
    foreach (file; files) {
        auto path = file.path;
        string source;
        try { source = cast(string)read(path); }
        catch (FileException error) {
            mem.diagnostic("ysh-d: Couldn't open file for --eval: " ~ error.msg);
            status = 1;
            return false;
        }

        auto argumentZero = mem.argumentZero;
        auto directoryDepth = mem.sourceDirectories.length;
        auto previousPurity = mem.pureEvaluation;
        mem.argumentZero = path;
        mem.pushSourceDirectory(path);
        mem.registerSource(source, 1, path, true);
        scope (exit) {
            mem.argumentZero = argumentZero;
            mem.sourceDirectories.length = directoryDepth;
            mem.pureEvaluation = previousPurity;
        }
        if (file.pureMode) mem.pureEvaluation = true;
        try { status = executeStartupProgram(source, mem); }
        catch (ProcReturn control) { status = mem.lastStatus = control.status; }
        catch (Errexit control) { status = mem.lastStatus = control.status; }
        catch (ShellExit control) { status = control.status; return false; }
        catch (ParseError error) {
            mem.diagnostic("ysh-d: " ~ path ~ ": " ~ error.msg);
            status = 1;
            return false;
        }
        catch (LexError error) {
            mem.diagnostic("ysh-d: " ~ path ~ ": " ~ error.msg);
            status = 1;
            return false;
        }
        catch (UnsetVariableError error) {
            mem.diagnostic("ysh-d: " ~ error.msg);
            status = error.status;
            return false;
        }
        catch (YshError error) {
            mem.diagnostic("ysh-d: " ~ error.msg);
            status = mem.lastStatus = error.status;
        }
        if (status && mem.errexit) return false;
    }
    return true;
}

private struct StartupRc {
    bool interactive;
    bool headless;
    bool printStatus;
    bool norc;
    string file;
    string directory;
}

private struct MainLocation {
    string label;
    size_t firstLine = 1;
}

private enum SourceTool { disabled, abbreviated, validationOnly, lossless, lint, dependencies, rewrite, tokens }

private size_t locationLine(string argument) {
    import std.conv : to, ConvException;
    try { return to!size_t(argument); }
    catch (ConvException error) {
        throw new UsageError("--location-start-line requires a non-negative integer: " ~ argument);
    }
}

private string startupHome(Memory mem) {
    bool defined;
    auto home = mem.getEnv("HOME", null, &defined);
    if (defined) return home;
    auto account = getpwuid(getuid());
    if (account !is null && account.pw_dir !is null) return account.pw_dir.fromStringz().idup;
    mem.diagnostic(mem.helpBuiltin.shellLanguage ~ ": Failed to get home dir from $HOME or getpwuid()");
    throw new ShellExit(1);
}

private void executeRcFile(Memory mem, string path) {
    string source;
    try { source = cast(string)read(path); }
    catch (FileException error) {
        if (error.errno == ENOENT) return;
        mem.diagnostic("ysh-d: I/O error (main): " ~ error.msg);
        throw new ShellExit(2);
    }

    // RC files share the command-line argument frame and only scope _this_dir.
    auto directoryDepth = mem.sourceDirectories.length;
    mem.pushSourceDirectory(path);
    scope (exit) mem.sourceDirectories.length = directoryDepth;
    try { executeStartupProgram(source, mem); }
    catch (ProcReturn control) { mem.lastStatus = control.status; }
    catch (Errexit control) { mem.lastStatus = control.status; control.report(mem); }
    catch (ParseError error) { mem.diagnostic("ysh-d: " ~ path ~ ": " ~ error.msg); }
    catch (LexError error) { mem.diagnostic("ysh-d: " ~ path ~ ": " ~ error.msg); }
    catch (YshError error) {
        mem.diagnostic("ysh-d: " ~ path ~ ": " ~ error.msg);
        mem.lastStatus = error.status;
    }
}

private void runStartupRc(Memory mem, StartupRc rc, string home) {
    auto language = mem.helpBuiltin.shellLanguage;
    bool loadsConfig = rc.interactive || rc.headless;
    if (!loadsConfig || rc.norc) {
        auto reason = loadsConfig ? "with --norc" : "in non-interactive shell";
        if (rc.file !is null) mem.diagnostic(language ~ " warning: --rcfile ignored " ~ reason);
        if (rc.directory !is null) mem.diagnostic(language ~ " warning: --rcdir ignored " ~ reason);
        return;
    }

    auto defaultFile = buildPath(home, ".config", "oils", language ~ "rc");
    auto file = rc.file is null ? defaultFile : rc.file;
    auto directory = rc.directory is null ? defaultFile ~ ".d" : rc.directory;
    // Freeze the libc glob before executing the first rc file. Keep paths
    // relative when supplied that way, as the rc file can change cwd.
    auto fragments = globPaths(buildPath(directory, "*"), mem, false);
    executeRcFile(mem, file);
    foreach (fragment; fragments) executeRcFile(mem, fragment);
}

private int runInteractiveStdin(Memory mem, bool printStatus) {
    import yshd.io_stream : StreamReadError, readRawLine;
    import yshd.terminal_editor : TerminalEditor;

    TerminalEditor editor;
    bool triedEditor;
    scope (exit) if (editor !is null) editor.close();

    return executeInteractiveCommand(null, mem, (bool continuing, string pending) {
        mem.outputFile.flush();
        auto prompt = continuing ? "> " : renderInteractivePrompt(mem);
        string line;
        bool eof;
        bool interrupted;
        try {
            auto inputFile = mem.inputFile;
            auto outputFile = mem.outputFile;
            // An exec redirection can change the descriptors between prompts.
            auto terminal = TerminalEditor.supports(inputFile, outputFile);
            if (terminal && !triedEditor) {
                editor = TerminalEditor.open(mem);
                triedEditor = true;
            }
            if (!terminal || editor is null) {
                mem.errorFile.write(prompt);
                mem.errorFile.flush();
                void collectSignals() {
                    if (mem.traps.runPending(mem, true)) interrupted = true;
                }
                line = readRawLine(inputFile, eof, true, &collectSignals);
                collectSignals();
            } else {
                auto input = editor.readLine(inputFile, outputFile, prompt, mem.history.editorEntries(),
                    (string buffer, size_t cursor) {
                        // Exceptions cannot unwind through the C Readline callback.
                        try { return completeInteractiveLine(buffer, cursor, mem, pending); }
                        catch (ShellExit error) { mem.diagnostic("oils: Ignoring 'exit' in completion plugin"); }
                        catch (ErrnoException error) { mem.diagnostic("oils: I/O error (completion): " ~ error.msg); }
                        catch (Exception error) { mem.diagnostic("oils: Error while completing: " ~ error.msg); }
                        return null;
                    });
                if (input.interrupted) {
                    mem.outputFile.writeln();
                    mem.outputFile.flush();
                    mem.traps.runPending(mem, true);
                    return InteractiveInputLine(null, false, true);
                }
                line = input.text;
                eof = line is null;
            }
        } catch (StreamReadError error) {
            mem.diagnostic("ysh-d: I/O error (interactive input): " ~ error.msg);
            throw new ShellExit(2);
        }
        // A partial line without LF is only returned after the descriptor
        // reaches EOF. The parser still gets to evaluate that last line.
        if (line.length && line[$ - 1] != '\n') eof = true;
        auto expansion = mem.history.expand(line, mem.options);
        if (expansion.error !is null) {
            mem.outputFile.writeln("history: ", expansion.error);
            return InteractiveInputLine(null, eof, true, interrupted);
        }
        if (expansion.changed) mem.outputFile.writeln("! ", expansion.line);
        mem.history.record(expansion.line);
        if (eof) mem.outputFile.writeln("^D");
        return InteractiveInputLine(expansion.line, eof, false, interrupted);
    }, printStatus);
}

private void evaluateHeadless(Memory mem, string source, string label, bool pathLabel) {
    mem.registerSource(source, 1, label, pathLabel);
    try { executeHeadlessProgram(source, mem); }
    catch (ProcReturn control) { mem.lastStatus = control.status; }
    catch (Errexit control) { mem.lastStatus = control.status; control.report(mem); }
    // Batch2 reports parse errors without changing the last executed status.
    catch (ParseError error) { reportSourceError(mem, error); }
    catch (LexError error) { reportSourceError(mem, error); }
    catch (YshError error) {
        reportSourceError(mem, error);
        mem.lastStatus = error.status;
    }
}

private int runBatch(Memory mem, StartupEval[] evalPaths, scope string delegate() loadMain,
        string mainPath = null, StartupRc rc = StartupRc.init, MainLocation location = MainLocation.init,
        SourceTool tool = SourceTool.disabled) {
    mem.jobs.ownsAllChildren = true;
    if (mainPath !is null) mem.mainDebugSource = mainPath;
    JobTerminal terminal;
    // EXIT traps and their signal restoration run before returning the tty to
    // the parent process group.
    scope (exit) if (terminal !is null) terminal.restoreForExit();
    mem.traps.initializeMain();
    scope (exit) mem.traps.restore();
    // Capture HOME before --eval can change it. Resolve relative paths after
    // evaluating startup files so a change of cwd there affects discovery.
    string home;
    if (rc.interactive || rc.headless) home = startupHome(mem);
    int status;
    if (!runStartupFiles(mem, evalPaths, status)) return status;
    if (rc.interactive) mem.options.enableInteractive();
    if (rc.headless) {
        mem.options.set("redefine_const", true);
        mem.options.set("redefine_source", true);
    }
    if (rc.interactive || rc.headless) {
        mem.initializeInteractivePrompt();
        mem.initializeInteractiveHistory(buildPath(home, ".local", "share", "oils",
            mem.helpBuiltin.shellLanguage ~ "_history"));
    }
    if (mainPath is null) runStartupRc(mem, rc, home);

    auto source = loadMain is null || (rc.headless && mainPath is null) ? null : loadMain();
    if (mem.helpBuiltin.shellLanguage == "osh" && tool == SourceTool.disabled)
        source = oshPhysicalLines(source);
    if (mainPath !is null) {
        runStartupRc(mem, rc, home);
        mem.pushSourceDirectory(mainPath);
    }
    auto label = location.label !is null ? location.label : mainPath !is null ? mainPath :
        rc.headless ? "[ headless ]" : "[ stdin ]";
    auto pathLabel = location.label is null && mainPath !is null;
    mem.registerSource(source, location.firstLine, label, pathLabel);
    if (rc.interactive && !rc.headless) mem.history.load(mem.historyPath());
    try {
        if (rc.headless) {
            status = runHeadless(mem, (string request) { evaluateHeadless(mem, request, label, pathLabel); });
        } else if (tool == SourceTool.dependencies) {
            auto dependencies = commandDependencies(source, mem.options);
            foreach (word; dependencies.dynamicWords)
                mem.errorFile.writeln("Couldn't statically evaluate ", resourcePathRepr(word));
            foreach (program; dependencies.programs) mem.outputFile.writeln(program);
            return 0;
        } else if (tool == SourceTool.abbreviated) {
            import yshd.pretty : terminalWidth;
            mem.outputFile.writeln(syntaxTreeText(source, mem.options, terminalWidth(mem.outputFile.fileno())));
            return 0;
        } else if (tool == SourceTool.rewrite) {
            import yshd.program : rewriteShellSource;
            mem.outputFile.rawWrite(rewriteShellSource(source, mem.options));
            return 0;
        } else if (tool == SourceTool.tokens) {
            auto report = sourceTokenReport(source, mem.options, label, pathLabel);
            mem.outputFile.rawWrite(report.output);
            mem.errorFile.rawWrite(report.diagnostic);
            return 0;
        } else if (tool != SourceTool.disabled ||
                (!rc.interactive && mem.options.get("noexec"))) {
            parseProgram(source, ReturnMode.shell, mem.options);
            final switch (tool) {
            case SourceTool.disabled: break;
            case SourceTool.abbreviated, SourceTool.dependencies, SourceTool.rewrite, SourceTool.tokens: assert(0);
            case SourceTool.validationOnly: mem.errorFile.writeln("AST not printed."); break;
            case SourceTool.lossless: mem.outputFile.rawWrite(source); break;
            case SourceTool.lint: mem.outputFile.writeln("TODO"); break;
            }
            return 0;
        } else if (loadMain is null) {
            // Forced-interactive command strings and redirected input have no
            // terminal job-control scope.
            if (mem.inputFile.isOpen && mem.errorFile.isOpen)
                terminal = JobTerminal.acquire(mem.inputFile.fileno(), mem.errorFile.fileno());
            mem.jobs.terminal = terminal;
            mem.jobs.controlEnabled = terminal !is null;
            status = runInteractiveStdin(mem, rc.printStatus);
        }
        else if (rc.interactive) status = executeInteractiveCommand(source, mem, null, rc.printStatus);
        else { executeProgram(source, mem); status = mem.lastStatus; }
    }
    catch (Errexit control) { status = mem.lastStatus = control.status; control.report(mem); }
    catch (ShellExit control) { status = control.status; }
    catch (ProcReturn control) { status = mem.lastStatus = control.status; }
    catch (InterpreterFailure error) {
        mem.diagnostic("ysh-d: internal interpreter failure: " ~ error.msg);
        return 1;
    }
    catch (YshError error) {
        reportSourceError(mem, error);
        status = mem.lastStatus = error.status;
    }
    catch (FileException error) { mem.errorFile.writeln("ysh-d: ", error.msg); status = 1; }
    // bin/oils_for_unix.py:main treats raw, unhandled I/O failures as2.
    // Ordinary builtin I/O failures have already returned their own status.
    catch (ErrnoException error) {
        mem.diagnostic("ysh-d: I/O error (main): " ~ error.msg);
        return 2;
    }
    status = mem.traps.finish(mem, status);
    if (rc.interactive && !rc.headless) mem.history.save(mem.historyPath());
    mem.trace.writeProcessMetrics(mem);
    if (mem.crashDump !is null) mem.crashDump.write(mem, status);
    return status;
}

private int runBatchSource(string source, Memory mem) {
    return runBatch(mem, [], () => source);
}

// The reference OSH lexer reads a physical line at a time, with NUL
// marking the end of each input buffer. Leave inspection input untouched.
private string oshPhysicalLines(string source) {
    import std.array : appender;
    auto nul = source.indexOf('\0');
    if (nul < 0) return source;
    auto result = appender!string();
    while (nul >= 0) {
        if (nul == 0 || source[nul - 1] == '\n') {
            import yshd.value : FatalRuntimeError;
            throw new FatalRuntimeError("NUL at the start of an input line");
        }
        result.put(source[0 .. nul]);
        source = source[nul .. $];
        auto newline = source.indexOf('\n');
        if (newline < 0) return result.data;
        source = source[newline + 1 .. $];
        nul = source.indexOf('\0');
    }
    result.put(source);
    return result.data;
}

private string readBatchStdin() {
    string source;
    while (true) {
        auto line = stdin.readln();
        if (!line.length) return source;
        source ~= line;
    }
}

int main(string[] args) {
    // Match reference startup: numeric formatting stays in the C locale,
    // while libc's regex/character-width operations use LC_CTYPE from ENV.
    if (setlocale(LC_CTYPE, "") is null) stderr.writeln("ysh-d: setlocale(LC_CTYPE) failed");
    auto applet = baseName(args[0]);
    if (args.length > 1 && args[1] == "--edit") {
        import yshd.command_editor : runEditor;
        return runEditor(args[2 .. $], stdin, stdout, stderr);
    }
    if ((applet == "osh" || applet == "osh-d") && setlocale(LC_COLLATE, "") is null)
        stderr.writeln("ysh-d: setlocale(LC_COLLATE) failed");
    try {
        size_t sourceIndex = 1;
        bool literalPath;
        bool commandString;
        bool versionRequested;
        bool helpRequested;
        string requestedTool;
        string astFormat;
        bool showShellOptions;
        bool xtraceToDebugFile;
        string debugPath;
        StartupEval[] evalPaths;
        StartupRc rc;
        MainLocation location;
        // The reference selects its initial option group before applying CLI
        // flags. The shared OSH mode is also needed by inherited upgrade tests.
        auto executableName = baseName(args[0]);
        auto options = new ShellOptions(executableName != "osh" && executableName != "osh-d");
        while (sourceIndex < args.length) {
            auto option = args[sourceIndex];
            if (option == "--help") {
                helpRequested = true;
                ++sourceIndex;
            } else if (option == "--version") {
                versionRequested = true;
                ++sourceIndex;
            } else if (option == "--eval" || option == "--eval-pure") {
                ++sourceIndex;
                if (sourceIndex == args.length) throw new UsageError(option ~ " requires a file path");
                evalPaths ~= StartupEval(args[sourceIndex++], option == "--eval-pure");
            } else if (option == "--rcfile" || option == "--rcdir") {
                ++sourceIndex;
                if (sourceIndex == args.length) throw new UsageError(option == "--rcfile" ?
                    "--rcfile requires a file path" : "--rcdir requires a directory path");
                auto path = args[sourceIndex++];
                if (option == "--rcfile") rc.file = path;
                else rc.directory = path;
            } else if (option == "--norc") {
                rc.norc = true;
                ++sourceIndex;
            } else if (option == "--headless") {
                rc.headless = true;
                ++sourceIndex;
            } else if (option == "--print-status") {
                rc.printStatus = true;
                ++sourceIndex;
            } else if (option == "--login") {
                // The reference accepts the flag without changing startup.
                ++sourceIndex;
            } else if (option == "--debug-file") {
                ++sourceIndex;
                if (sourceIndex == args.length) throw new UsageError("--debug-file requires a file path");
                debugPath = args[sourceIndex++];
            } else if (option == "--xtrace-to-debug-file") {
                xtraceToDebugFile = true;
                ++sourceIndex;
            } else if (option == "--location-str" || option == "--location-start-line") {
                ++sourceIndex;
                if (sourceIndex == args.length) throw new UsageError(option ~ " requires an argument");
                auto argument = args[sourceIndex++];
                if (option == "--location-str") location.label = "-- " ~ argument;
                else location.firstLine = locationLine(argument);
            } else if (option == "--tool") {
                ++sourceIndex;
                if (sourceIndex == args.length) throw new UsageError("--tool requires a tool name");
                requestedTool = args[sourceIndex++];
                switch (requestedTool) {
                case "cat-em", "syntax-tree", "fmt", "lossless-cat", "lint", "deps", "ysh-ify", "tokens": break;
                default: throw new UsageError("untranslated shell tool: " ~ requestedTool);
                }
            } else if (option == "-n") {
                options.setOld("noexec", true);
                ++sourceIndex;
            } else if (option == "--ast-format" || option.startsWith("--ast-format=")) {
                if (option == "--ast-format") {
                    ++sourceIndex;
                    if (sourceIndex == args.length) throw new UsageError("--ast-format requires a format");
                    astFormat = args[sourceIndex];
                } else astFormat = option["--ast-format=".length .. $];
                if (astFormat != "none" && astFormat != "abbrev-text")
                    throw new UsageError("Untranslated AST format: " ~ astFormat);
                ++sourceIndex;
            } else if (option == "--" || option == "-") {
                ++sourceIndex;
                literalPath = true;
                break;
            } else if (option.length > 1 && (option[0] == '-' || option[0] == '+')) {
                bool enabled = option[0] == '-';
                for (size_t flagIndex = 1; flagIndex < option.length; ++flagIndex) {
                    auto flag = option[flagIndex];
                    if (flag == 'c') {
                        commandString = true;
                    } else if (flag == 'i') {
                        rc.interactive = true;
                    } else if (flag == 'l') {
                        // Short spelling of the reference's inert login flag.
                    } else if (flag == 'o' || flag == 'O') {
                        if (sourceIndex + 1 == args.length) {
                            showShellOptions = true;
                            continue;
                        }
                        // Each -o in a cluster consumes its own following word.
                        ++sourceIndex;
                        options.set(args[sourceIndex], enabled);
                    } else {
                        options.setOld(ShellOptions.shortName(flag), enabled);
                    }
                }
                ++sourceIndex;
            } else {
                break;
            }
        }
        // As in core/shell.py, validate flags before reporting identity, then
        // return without opening a source file or executing a command.
        if (commandString && args.length == sourceIndex) {
            stderr.writeln("ysh-d: -c requires program text");
            return 2;
        }
        if (helpRequested) return printHelp(args[0]);
        if (versionRequested) return printVersion();
        if (requestedTool == "cat-em") {
            if (commandString || (!literalPath && sourceIndex < args.length && args[sourceIndex] == "-"))
                ++sourceIndex;
            try {
                auto status = printEmbeddedFiles(defaultResourceLoader(args[0]), args[sourceIndex .. $], stdout, stderr);
                drainBufferedOutput(stdout);
                return status;
            } catch (ErrnoException error) {
                stderr.writeln("ysh-d: I/O error (main): ", error.msg);
                return 2;
            }
        }
        if (showShellOptions) {
            foreach (number; options.visible(true))
                stdout.writeln("set ", options.get(number) ? "-" : "+", "o ", ShellOptions.spec(number).name);
            drainBufferedOutput(stdout);
            return 0;
        }

        auto tool = SourceTool.disabled;
        if (requestedTool == "syntax-tree" || (options.get("noexec") &&
                (astFormat == "abbrev-text" || requestedTool.length))) {
            tool = astFormat == "none" ? SourceTool.validationOnly : SourceTool.abbreviated;
            rc.interactive = false;
        } else if (requestedTool == "deps") {
            tool = SourceTool.dependencies;
            rc.interactive = false;
        } else if (!rc.interactive) {
            if (requestedTool == "fmt" || requestedTool == "lossless-cat") tool = SourceTool.lossless;
            if (requestedTool == "lint") tool = SourceTool.lint;
            if (requestedTool == "ysh-ify") tool = SourceTool.rewrite;
            if (requestedTool == "tokens") tool = SourceTool.tokens;
        }
        if (debugPath is null) {
            import core.stdc.stdlib : getenv;
            import core.sys.posix.unistd : getpid;
            import std.conv : to;
            if (auto directory = getenv("OILS_DEBUG_DIR"))
                debugPath = buildPath(directory.fromStringz().idup, to!string(getpid()) ~ "-osh.log");
        }
        auto debugLog = startupDebugLog(debugPath, args);
        Memory configuredMemory(string argumentZero, string[] arguments) {
            auto mem = shellMemory(args[0], argumentZero, arguments, options);
            if (xtraceToDebugFile) mem.trace.redirectTo(debugLog);
            return mem;
        }
        if (location.label is null) location.firstLine = 1;
        if (!rc.headless && tool == SourceTool.disabled && !commandString &&
                sourceIndex == args.length && isatty(stdin.fileno())) rc.interactive = true;
        if (rc.interactive && !commandString) {
            auto argumentZero = sourceIndex < args.length ? args[sourceIndex++] : args[0];
            auto mem = configuredMemory(argumentZero, args[sourceIndex .. $]);
            return runBatch(mem, evalPaths, null, null, rc, location);
        }
        if (!commandString && (sourceIndex == args.length || (!literalPath && args[sourceIndex] == "-"))) {
            // The Oils spec harness invokes shells without argv and sends each
            // test case on stdin. Batch stdin is therefore a first-class YSH
            // entry path rather than an error case.
            auto mem = configuredMemory(args[0], args[sourceIndex < args.length ? sourceIndex + 1 : sourceIndex .. $]);
            return runBatch(mem, evalPaths, () => readBatchStdin(), null, rc, location, tool);
        }

        if (commandString) {
            // Only the next argv member is source. Later words initialize
            // $0 and ARGV; they must never be joined into executable text.
            auto source = args[sourceIndex];
            auto argumentZero = args.length > sourceIndex + 1 ? args[sourceIndex + 1] : args[0];
            auto arguments = args.length > sourceIndex + 2 ? args[sourceIndex + 2 .. $] : [];
            auto mem = configuredMemory(argumentZero, arguments);
            if (args.length > sourceIndex + 1) mem.mainDebugSource = argumentZero;
            if (location.label is null) location.label = "[ -c flag ]";
            return runBatch(mem, evalPaths, () => source, null, rc, location, tool);
        }

        if (evalPaths.length || rc.headless || rc.file !is null || rc.directory !is null || options.get("noexec") || literalPath ||
                tool != SourceTool.disabled ||
                exists(args[sourceIndex]) || args.length > sourceIndex + 1) {
            auto path = args[sourceIndex];
            auto mem = configuredMemory(path, args[sourceIndex + 1 .. $]);
            return runBatch(mem, evalPaths, () => cast(string)read(path), path, rc, location, tool);
        }

        auto source = args[sourceIndex .. $].join(" ");
        writeln(repr(evaluate(source)));
        return 0;
    } catch (ShellExit control) {
        return control.status;
    } catch (ProcReturn control) {
        return control.status;
    } catch (ParseError error) {
        stderr.writeln("ysh-d: ", error.msg);
        return 2;
    } catch (LexError error) {
        stderr.writeln("ysh-d: ", error.msg);
        return 2;
    } catch (UsageError error) {
        stderr.writeln("ysh-d: ", error.msg);
        return 2;
    } catch (InterpreterFailure error) {
        stderr.writeln("ysh-d: internal interpreter failure: ", error.msg);
        return 1;
    } catch (YshError error) {
        stderr.writeln("ysh-d: ", error.msg);
        return error.status;
    } catch (ResourceError error) {
        stderr.writeln("ysh-d: I/O error (main): ", error.msg);
        return 2;
    } catch (FileException error) {
        stderr.writeln("ysh-d: ", error.msg);
        return 1;
    } catch (ErrnoException error) {
        stderr.writeln("ysh-d: I/O error (main): ", error.msg);
        return 2;
    }
}

unittest {
    import core.stdc.stdio : ferror;
    auto output = File("/dev/full", "w");
    output.write("buffered help bytes");
    drainBufferedOutput(output);
    assert(ferror(output.getFP()) == 0);
    output.flush(); // A later mandatory runtime drain must also succeed.
}

unittest {
    import yshd.help_resources : EmbeddedResourceLoader;

    auto loader = new EmbeddedResourceLoader();
    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    enum first = "stdlib/ysh/math.ysh";
    enum second = "stdlib/osh/two.sh";
    assert(printEmbeddedFiles(loader, [first, "missing'μ", second, "missing-later"], output, errors) == 1);
    output.rewind();
    auto expected = loader.get(first) ~ "\n" ~ loader.get(second) ~ "\n";
    auto buffer = new char[expected.length + 1];
    assert(output.rawRead(buffer) == expected);
    errors.rewind();
    assert(errors.readln() == "cat-em: \"missing'\\xce\\xbc\" not found\n");
    assert(errors.readln() == "cat-em: 'missing-later' not found\n");
    assert(errors.readln().length == 0);
    assert(main(["ysh-d", "--tool", "cat-em", "-c", "exit 91"]) == 0);
}

unittest {
    // Preserve trivia and invalid UTF-8 as bytes, without executing commands
    // or writing partial tool output when the full source fails to parse.
    enum source = "  # byte: \xFF\nexit 91\t ";
    foreach (tool, expected; [SourceTool.lossless: source, SourceTool.lint: "TODO\n"]) {
        auto output = File.tmpfile();
        auto errors = File.tmpfile();
        auto mem = new Memory(output, errors);
        assert(runBatch(mem, [], () => source, null, StartupRc.init, MainLocation.init, tool) == 0);
        output.rewind();
        char[] bytes = new char[expected.length + 1];
        assert(output.rawRead(bytes) == expected);
        assert(errors.readln().length == 0);

        mem.outputFile = File.tmpfile();
        assert(runBatch(mem, [], () => "exit 91\nvar x = 1 +", null, StartupRc.init,
            MainLocation.init, tool) == 2);
        mem.outputFile.rewind();
        assert(mem.outputFile.rawRead(bytes).length == 0);
    }
}

unittest {
    assert(oshPhysicalLines("one \0two\nthree\nfour\0junk") == "one three\nfour");
    import std.exception : assertThrown;
    import yshd.value : FatalRuntimeError;
    assertThrown!FatalRuntimeError(oshPhysicalLines("\0ignored\necho bad\n"));
    assertThrown!FatalRuntimeError(oshPhysicalLines("one\n\0ignored\necho bad\n"));
    assert(main(["osh-d", "-c", "test ! -v ARGV && test \"$1\" = arg", "osh", "arg"]) == 0);
    assert(main(["osh-d", "-c", "export pending; test ! -v pending && ! declare -p pending"]) == 0);
    assert(main(["osh-d", "-c", "export pending; pending=ready; test \"$(printenv pending)\" = ready"]) == 0);
    assert(main(["osh-d", "-c", "f() { n=$(( $* )); }; f 3 + 4; test $n = 7"]) == 0);
    assert(main(["osh-d", "-c", "for i\nin one two\ndo last=$i; done; test $last = two"]) == 0);
    assert(main(["osh-d", "-c", "for i; in one two; do true; done"]) == 2);
    assert(main(["osh-d", "-c", "if false; then echo ${(m)x}; fi"]) == 0);
    assert(main(["osh-d", "-c", "echo ${(m)x}"]) == 1);
    assert(main(["osh-d", "-c", "x=aa; test \"${x//a/{y}}\" = '{y{y}'"]) == 0);
    assert(main(["osh-d", "-c", "x=aa; test \"${x//a/\\{y\\}}\" = '{y}{y}'"]) == 0);
    foreach (code; [";", "do echo bad", "}", "echo ${%}", "echo $(if true)", "foo$identity('x')"]) {
        assert(main(["osh-d", "-c", code]) == 2, code);
    }
}

unittest {
    assert(main(["osh-d", "+c", "exit 23"]) == 23);
    assert(main(["osh-d", "-c", "-", "exit 24"]) == 24);
    assert(main(["osh-d", "-oo", "errexit", "noglob", "-c", "false; exit 25"]) == 1);
}

unittest {
    assert(versionDescription().indexOf("\nImplementation: native D translation (partial)") >= 0);
    assert(main(["ysh-d", "--help", "--version", "-c", "exit 91"]) == 0);
    assert(main(["ysh-d", "--help", "--invalid-help-control"]) == 2);
    assert(main(["ysh-d", "--help", "-c"]) == 2);
    assert(main(["ysh-d", "-c", "exit 23", "--help"]) == 23);
    assert(main(["ysh-d", "--version"]) == 0);
    assert(main(["osh-d", "-e", "--version"]) == 0);
    assert(main(["ysh-d", "--version", "-c", "exit 91"]) == 0);
    assert(main(["ysh-d", "--version", "--invalid-version-control"]) == 2);
    assert(main(["ysh-d", "--version", "-c"]) == 2);
    assert(main(["ysh-d", "--help", "--version", "-c", "exit 91"]) == 0);
    assert(main(["ysh-d", "--help", "--invalid-help-control"]) == 2);
    assert(main(["ysh-d", "--help", "-c"]) == 2);
    assert(main(["ysh-d", "-c", "exit 23", "--version"]) == 23);
    assert(main(["ysh-d", "-c", "case ('μx') { / <capture dot> / { assert [_group(1) === 'μ'] } }"]) == 0);
    // CLI words after -c belong to argv, even when they look executable.
    assert(main(["ysh-d", "-c", "true", "not-source", "echo", "wrong"]) == 0);
    assert(main(["ysh-d", "-c", "true;", "exit 91"]) == 0);
    assert(main(["ysh-d", "-c", "false"]) == 1);
    assert(main(["ysh-d", "+e", "-c", "false; echo -n"]) == 0);
    assert(main(["ysh-d", "+e", "-c", "false; write -n"]) == 0);
    assert(main(["ysh-d", "-c", "false; echo -n"]) == 1);
    assert(main(["ysh-d", "-n", "+n", "-c", "exit 23"]) == 23);
    assert(main(["ysh-d", "-c", "set -n; exit 23"]) == 0);
    assert(main(["ysh-d", "-c", "exit 23"]) == 23);
    assert(main(["ysh-d", "--ast-format", "none", "-n", "-c",
        "exit 91; var x = missing(1 / 0); echo $undefined; source /no/such/file"]) == 0);
    assert(main(["ysh-d", "-n", "-c", "if (false) { var x = 1 + }"]) == 2);
    assert(main(["ysh-d", "-n", "-c", "proc unused { echo $[1 +] }"]) == 2);
    auto mem = shellMemory("ysh-d", "script with spaces.grease", ["one word", "two"]);
    assert(mem.argumentZero == "script with spaces.grease");
    assert(mem.get("ARGV").listValue.length == 2);
    assert(mem.get("ARGV").listValue.items[0].stringValue == "one word");
}

version (linux) unittest {
    import std.conv : to;
    import std.stdio : File;
    // A real file plus arguments used to enter the expression diagnostic path.
    // Keep executable-looking argument bytes out of the parsed source.
    auto script = File.tmpfile();
    script.write("assert [len(ARGV) === 2]\n",
        "assert [ARGV[0] === 'one word']\n",
        "assert [ARGV[1] === 'exit 91']\n");
    script.flush();
    auto path = "/proc/self/fd/" ~ to!string(script.fileno());
    assert(main(["ysh-d", path, "one word", "exit 91"]) == 0);
    auto failedScript = File.tmpfile();
    failedScript.write("false\n");
    failedScript.flush();
    auto failedPath = "/proc/self/fd/" ~ to!string(failedScript.fileno());
    assert(main(["ysh-d", failedPath]) == 1);
}

version (Posix) unittest {
    import core.sys.posix.signal : sigaction, sigaction_t, SIGINT;
    import std.stdio : File;
    import yshd.value : Value;

    string contents(File file) {
        file.flush();
        file.rewind();
        string result, line;
        while ((line = file.readln()).length) result ~= line;
        return result;
    }

    // Check the commands actually run and recorded, independent of terminal
    // echo. The history pre-lexer expands !! in double quotes, skips single
    // quotes and never expands an inserted command a second time.
    foreach (ysh; [false, true]) {
        auto input = File.tmpfile();
        input.write("echo 33\necho \"!!\"\necho '!!'\necho \"!!\"\n!99\n!2\n");
        input.rewind();
        auto mem = new Memory(input, File.tmpfile(), File.tmpfile());
        mem.options = new ShellOptions(ysh);
        mem.options.enableInteractive();
        mem.baseEnvironment.set("PS1", Value.str(""));
        assert(runInteractiveStdin(mem, false) == 0);
        assert(contents(mem.outputFile) ==
            "33\n! echo \"echo 33\"\n\necho 33\n!!\n" ~
            "! echo \"echo '!!'\"\n\necho '!!'\nhistory: !99: not found\n" ~
            "! echo \"echo 33\"\n\necho 33\n^D\n");
        assert(mem.history.editorEntries() == [
            "echo 33", `echo "echo 33"`, "echo '!!'", `echo "echo '!!'"`, `echo "echo 33"`]);
    }

    // Grease parses |& but rejects it before executing any pipeline stage.
    foreach (negated; ["", "! "]) {
        auto output = File.tmpfile(), errors = File.tmpfile();
        auto mem = shellMemory("ysh-d", "pipe-amp.grease", []);
        mem.outputFile = output;
        mem.errorFile = errors;
        auto source = negated ~ "echo producer |&\n echo consumer | cat";
        assert(runBatchSource(source, mem) == 1);
        assert(contents(output) == "");
        assert(contents(errors).indexOf("fatal: |& isn't supported\n") >= 0);

        mem.outputFile = output = File.tmpfile();
        mem.errorFile = errors = File.tmpfile();
        assert(runBatch(mem, [], () => source, null, StartupRc.init,
            MainLocation.init, SourceTool.abbreviated) == 0);
        assert(contents(output).indexOf(`ops:[<Op_PipeAmp "|&"> <Op_Pipe "|">]`) >= 0);
        assert(contents(errors) == "");
    }

    {
        auto output = File.tmpfile(), errors = File.tmpfile();
        auto mem = shellMemory("ysh-d", "bad-pipe-amp.grease", []);
        mem.outputFile = output;
        mem.errorFile = errors;
        assert(runBatchSource("true; true\necho before; echo broken |& )", mem) == 2);
        assert(contents(output) == "");
        assert(contents(errors).indexOf("Invalid word while parsing command") >= 0);
    }

    {
        auto output = File.tmpfile(), errors = File.tmpfile();
        auto mem = shellMemory("osh-d", "background-pipe-amp.grease", [], new ShellOptions());
        mem.outputFile = output;
        mem.errorFile = errors;
        assert(runBatchSource("{ echo producer; echo diagnostic >&2; } |& cat & wait", mem) == 0);
        assert(contents(output) == "producer\n");
        assert(contents(errors) == "diagnostic\n");
    }

    auto output = File.tmpfile(), errors = File.tmpfile();
    auto mem = shellMemory("ysh-d", "internal-failure.grease", []);
    mem.outputFile = output;
    mem.errorFile = errors;
    sigaction_t before, after;
    assert(sigaction(SIGINT, null, &before) == 0);
    assert(runBatchSource(`
        trap --add EXIT { echo EXIT }
        getopts abc opt -abc
        getopts x opt -x
        echo resumed
    `, mem) == 1);
    assert(contents(output) == "", "an internal interpreter failure ran the EXIT trap");
    assert(contents(errors) == "ysh-d: internal interpreter failure: getopts: option byte index out of range\n");
    assert(sigaction(SIGINT, null, &after) == 0);
    assert(before.sa_handler == after.sa_handler, "internal failure skipped signal restoration");

    output = File.tmpfile();
    errors = File.tmpfile();
    mem = shellMemory("ysh-d", "ordinary-failure.grease", []);
    mem.outputFile = output;
    mem.errorFile = errors;
    mem.declareLocal("opt", Value.str("readonly"), true);
    assert(runBatchSource(`
        trap --add EXIT { echo EXIT }
        getopts a opt -a
        echo resumed
    `, mem) == 1);
    assert(contents(output) == "EXIT\n", "an ordinary fatal runtime error skipped the EXIT trap");
    assert(contents(errors).indexOf("Can't assign to readonly value 'opt'") >= 0);

    foreach (redirect; ["2>/dev/full", "2>&-"]) {
        output = File.tmpfile();
        errors = File.tmpfile();
        mem = shellMemory("ysh-d", "unhandled-io.grease", []);
        mem.outputFile = output;
        mem.errorFile = errors;
        assert(sigaction(SIGINT, null, &before) == 0);
        assert(runBatchSource("trap --add EXIT { echo EXIT }; hash-no-such-command " ~
            redirect ~ "; echo resumed", mem) == 2);
        assert(contents(output) == "", "an unhandled I/O failure ran EXIT or resumed evaluation");
        assert(contents(errors).indexOf("I/O error (main)") >= 0);
        assert(sigaction(SIGINT, null, &after) == 0);
        assert(before.sa_handler == after.sa_handler, "unhandled I/O skipped signal restoration");
    }
}
