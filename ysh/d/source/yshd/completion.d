module yshd.completion;

import std.algorithm : min, sort;
import std.conv : to;
import std.stdio : File;
import std.string : fromStringz, indexOf, split, startsWith;
import core.sys.posix.pwd : endpwent, getpwent, setpwent;

import yshd.command_lookup : completionBuiltinNames, invokableObject;
import yshd.completion_files : completionPaths;
import yshd.func_proc : YshProc;
import yshd.state : Frame, Memory;
import yshd.value : UsageError, ValueKind;

struct CompletionRequest {
    string line;
    size_t end;
    bool tsv8;
}

CompletionRequest parseCompletionRequest(string[] args) {
    CompletionRequest request;
    bool hasLine;
    size_t end = size_t.max;
    for (size_t i; i < args.length;) {
        auto flag = args[i++];
        if (flag == "--" || flag == "-" || !flag.startsWith("-")) break;
        string argument() {
            if (i == args.length) throw new UsageError("compexport: expected argument to " ~ flag);
            return args[i++];
        }
        switch (flag) {
        case "-c":
            request.line = argument();
            hasLine = true;
            break;
        case "--begin": case "--end":
            auto raw = argument();
            size_t value;
            try { value = to!size_t(raw); }
            catch (Exception error) { throw new UsageError("compexport: invalid integer for " ~ flag ~ ": " ~ raw); }
            if (flag == "--end") end = value;
            break;
        case "--format":
            auto format = argument();
            if (format != "jlines" && format != "tsv8")
                throw new UsageError("compexport: invalid output format " ~ format);
            request.tsv8 = format == "tsv8";
            break;
        default: throw new UsageError("compexport: invalid flag " ~ flag);
        }
    }
    if (!hasLine) throw new UsageError("compexport: expected a -c string, like sh -c");
    request.end = min(end, request.line.length);
    return request;
}

enum CompletionAction {
    aliases, binding, builtins, command, directory, exported, file, helpTopic,
    jobs, keyword, procedure, setOption, shellOption, signal, stopped, user, variable
}

enum completionKeywords = "⟦ [[ ¬ ! for while until do done in case esac if fi then else elif function time " ~
    "const var setvar setglobal call proc typed func { = } ]]";

struct CompletionCandidate {
    string name;
    bool path;
    bool prequoted;
}

final class CompletionOptions {
    bool filenames, nospace, defaultFiles, fallbackDirectories, extraDirectories;
    private string[] configuredNames;
    private bool[string] configuredValues;

    void set(string name, bool enabled, string builtinName) {
        switch (name) {
        case "bashdefault": break;
        case "filenames": filenames = enabled; break;
        case "nospace": nospace = enabled; break;
        case "default": defaultFiles = enabled; break;
        case "dirnames": fallbackDirectories = enabled; break;
        case "plusdirs": extraDirectories = enabled; break;
        default: throw new UsageError(builtinName ~ ": invalid option " ~ name);
        }
        if (name !in configuredValues) configuredNames ~= name;
        configuredValues[name] = enabled;
    }

    void applyTo(CompletionOptions target) {
        foreach (name; configuredNames) target.set(name, configuredValues[name], "compopt");
    }

    void print(File output) {
        output.write("  (");
        foreach (name; configuredNames) output.write(" ", name, "=", configuredValues[name] ? "1" : "0");
        output.writeln(" )");
    }
}

final class CompletionSpec {
    CompletionOptions options;
    CompletionAction[] actions;
    YshProc callback;
    string wordSource, prefix, suffix, filter, commandAction;
    bool hasWords, hasFilter, hasCommand;
    string[] registration;

    this() { options = new CompletionOptions; }

    void print(File output) {
        options.print(output);
        output.write("  actions: ");
        if (callback !is null) output.write("[ShellFuncAction ", callback.name, "] ");
        if (hasCommand) output.write("[CommandAction ", commandAction, "] ");
        foreach (action; actions) output.write(completionActionDescription(action));
        if (hasWords) output.write("DynamicWordsAction ");
        output.writeln();
        output.writeln("  extra: ", options.extraDirectories ? "FileSystemAction " : "");
        output.write("  else: ");
        if (options.defaultFiles) output.write("FileSystemAction ");
        if (options.fallbackDirectories) output.write("FileSystemAction ");
        output.writeln();
        output.writeln("  predicate: ", hasFilter ? "GlobPredicate " : "DefaultPredicate ");
        output.writeln("  prefix: ", prefix);
        // The reference's diagnostic prints the configured prefix on both lines.
        output.writeln("  suffix: ", prefix);
    }
}

// Keep the no-argument diagnostic separate from the reusable registrations
// requested by complete -p. Each name may subsequently have been rebound.
int listCompletionSpecs(Memory mem, string[] names) {
    import yshd.trace : encodedArgv, maybeShellQuote;
    if (names.length && names[0] == "--") names = names[1 .. $];
    if (!names.length) {
        names = mem.completionSpecs.keys;
        sort(names);
    }
    int status;
    foreach (name; names) {
        auto spec = mem.completionSpecs.get(name, null);
        if (spec is null) {
            mem.errorFile.writeln("complete: ", name, ": no completion specification");
            status = 1;
            continue;
        }
        auto selector = name == "__fallback" ? "-D" : name == "__first" ? "-E" :
            (name.startsWith("-") || name.startsWith("+") ? "-- " : "") ~ maybeShellQuote(name);
        mem.outputFile.writeln("complete ", encodedArgv(spec.registration), " ", selector);
    }
    return status;
}

// -C supplies a command name, unlike -F which mutates COMPREPLY in this
// interpreter. Capture newline-delimited results in a child. Neither the
// registered name nor any bytes typed at the prompt become shell source.
string[] completionCommandWords(string action, string command, string prefix, string previous,
        CompletionRequest request, Memory mem) {
    import yshd.process : captureSource;
    import yshd.program : executeProgram;
    import yshd.value : Value, YshDict;
    auto capture = captureSource(`"$1" "$2" "$3" "$4"`, mem, (string source, Memory child) {
        child.shellArguments = [action, command, prefix, previous];
        auto point = Value.str(to!string(request.end));
        auto line = Value.str(request.line);
        child.setShellVar("COMP_LINE", line, true);
        child.setShellVar("COMP_POINT", point, true);
        if (child.options.get("env_obj")) {
            auto bindings = new YshDict;
            bindings.set("COMP_LINE", line);
            bindings.set("COMP_POINT", point);
            child.pushEnvironment(bindings);
        }
        executeProgram(source, child);
        return child.lastStatus;
    });
    auto output = capture.stdoutText;
    if (!output.length) return [];
    if (output[$ - 1] == '\n') output = output[0 .. $ - 1];
    return output.split("\n");
}

private string completionActionDescription(CompletionAction action) {
    final switch (action) {
    case CompletionAction.aliases: return "DynamicStrDictAction ";
    case CompletionAction.command:
        return "FixedWordsAction DynamicStrDictAction DynamicProcDictAction FixedWordsAction " ~
            "FileSystemAction ExternalCommandAction ";
    case CompletionAction.directory, CompletionAction.file: return "FileSystemAction ";
    case CompletionAction.exported: return "???CompletionAction ";
    case CompletionAction.procedure: return "DynamicProcDictAction ";
    case CompletionAction.user: return "UserAction ";
    case CompletionAction.variable: return "VariablesAction ";
    case CompletionAction.binding, CompletionAction.builtins, CompletionAction.helpTopic,
            CompletionAction.jobs, CompletionAction.stopped, CompletionAction.keyword, CompletionAction.setOption,
            CompletionAction.shellOption, CompletionAction.signal:
        return "FixedWordsAction ";
    }
}

void printCompletionSpecs(Memory mem) {
    auto commands = mem.completionSpecs.dup;
    if ("__fallback" !in commands) {
        auto spec = new CompletionSpec;
        spec.actions = [CompletionAction.file];
        commands["__fallback"] = spec;
    }
    if ("__first" !in commands) {
        auto spec = new CompletionSpec;
        spec.actions = [CompletionAction.command];
        commands["__first"] = spec;
    }
    auto names = commands.keys;
    sort(names);
    auto output = mem.errorFile;
    output.writeln("[Commands]");
    foreach (name; names) {
        output.writeln(name, ":");
        commands[name].print(output);
    }
    output.writeln("[Patterns]\n");
}

CompletionAction namedCompletionAction(string name, string builtinName) {
    switch (name) {
    case "alias": return CompletionAction.aliases;
    case "binding": return CompletionAction.binding;
    case "builtin": return CompletionAction.builtins;
    case "command": return CompletionAction.command;
    case "directory": return CompletionAction.directory;
    case "export": return CompletionAction.exported;
    case "file": return CompletionAction.file;
    case "function": return CompletionAction.procedure;
    case "helptopic": return CompletionAction.helpTopic;
    case "job": return CompletionAction.jobs;
    case "stopped": return CompletionAction.stopped;
    case "keyword": return CompletionAction.keyword;
    case "setopt": return CompletionAction.setOption;
    case "shopt": return CompletionAction.shellOption;
    case "signal": return CompletionAction.signal;
    case "user": return CompletionAction.user;
    case "variable": return CompletionAction.variable;
    default: throw new UsageError(builtinName ~ ": invalid action " ~ name);
    }
}

YshProc findCompletionFunction(string name, Memory mem, string builtinName) {
    auto value = mem.builtins.shellFunctions.find(name);
    if (value !is null && value.kind == ValueKind.procValue) {
        auto callback = cast(YshProc)value.callableValue;
        if (callback !is null && callback.shellCompatible) return callback;
    }
    throw new UsageError(builtinName ~ ": shell function " ~ name ~ " not found");
}

bool completionFilterMatches(string filter, string candidate) {
    import yshd.pattern : matchesFnmatchPattern;
    const exclude = !filter.startsWith("!");
    auto pattern = exclude ? filter : filter[1 .. $];
    return matchesFnmatchPattern(pattern, candidate, false) != exclude;
}

CompletionSpec parseCompletionSpec(string[] args, Memory mem, out string[] commands) {
    auto spec = new CompletionSpec;
    bool first, fallback;
    size_t i;
    while (i < args.length) {
        auto flag = args[i];
        if (flag == "-" || flag == "--") { ++i; break; }
        if (!flag.startsWith("-") && !flag.startsWith("+")) break;
        ++i;
        string argument(char ch) {
            if (i == args.length) throw new UsageError("complete: expected argument to -" ~ ch);
            spec.registration ~= args[i];
            return args[i++];
        }
        foreach (char ch; flag[1 .. $]) {
            if (ch != 'D' && ch != 'E') spec.registration ~= flag[0 .. 1] ~ ch;
            switch (ch) {
            case 'D': fallback = true; break;
            case 'E': first = true; break;
            case 'W': spec.wordSource = argument(ch); spec.hasWords = true; break;
            case 'P': spec.prefix = argument(ch); break;
            case 'S': spec.suffix = argument(ch); break;
            case 'X': spec.filter = argument(ch); spec.hasFilter = true; break;
            case 'C': spec.commandAction = argument(ch); spec.hasCommand = true; break;
            case 'F': spec.callback = findCompletionFunction(argument(ch), mem, "complete"); break;
            case 'o': spec.options.set(argument(ch), flag[0] == '-', "complete"); break;
            case 'A': spec.actions ~= namedCompletionAction(argument(ch), "complete"); break;
            case 'a': spec.actions ~= CompletionAction.aliases; break;
            case 'b': spec.actions ~= CompletionAction.binding; break;
            case 'c': spec.actions ~= CompletionAction.command; break;
            case 'd': spec.actions ~= CompletionAction.directory; break;
            case 'e': spec.actions ~= CompletionAction.exported; break;
            case 'f': spec.actions ~= CompletionAction.file; break;
            case 'j': spec.actions ~= CompletionAction.jobs; break;
            case 'k': spec.actions ~= CompletionAction.keyword; break;
            case 'u': spec.actions ~= CompletionAction.user; break;
            case 'v': spec.actions ~= CompletionAction.variable; break;
            default: throw new UsageError("complete: invalid flag -" ~ ch);
            }
        }
    }
    commands = args[i .. $].dup;
    if (fallback) commands ~= "__fallback";
    if (first) commands ~= "__first";
    if (!commands.length) throw new UsageError("complete: expected one or more commands");
    if (!spec.actions.length && !spec.hasWords && spec.callback is null && !spec.hasCommand &&
            !spec.options.defaultFiles && !spec.options.fallbackDirectories)
        throw new UsageError("complete: no actions defined in completion");
    return spec;
}

CompletionCandidate[] completionActionCandidates(CompletionAction action, string prefix, Memory mem,
        string decorator = "") {
    import std.string : endsWith;
    import yshd.bind : completionBindingNames;
    import yshd.help_data : canonicalTopicMetadata;
    import yshd.option_data : optionSpecs;
    import yshd.traps : signalNames;

    if (action == CompletionAction.command) return completionCommands(prefix, mem);
    string[] names;
    bool path;
    final switch (action) {
    case CompletionAction.command: assert(0);
    case CompletionAction.aliases: names = mem.aliases.keys; sort(names); break;
    case CompletionAction.binding:
        mem.requireImpure("Readline function lookups");
        names = completionBindingNames(prefix);
        break;
    case CompletionAction.builtins: names = completionBuiltinNames(); break;
    case CompletionAction.directory: names = completionPaths(prefix, true); path = true; break;
    case CompletionAction.exported: names = mem.completionExportNames(); break;
    case CompletionAction.file: names = completionPaths(prefix, false); path = true; break;
    case CompletionAction.helpTopic: names = canonicalTopicMetadata().keys; sort(names); break;
    case CompletionAction.jobs, CompletionAction.stopped:
        // Job selectors are %N. A bare number selects a PID instead. The
        // bundled bash_completion registrations already supply % with -P.
        auto marker = decorator.endsWith("%") ? "" : "%";
        foreach (id; mem.jobs.completionJobIds(action == CompletionAction.stopped))
            names ~= marker ~ to!string(id);
        break;
    case CompletionAction.keyword: names = completionKeywords.split(); sort(names); break;
    case CompletionAction.procedure: names = completionProcedureNames(mem); break;
    case CompletionAction.setOption, CompletionAction.shellOption:
        auto builtinName = action == CompletionAction.setOption ? "set" : "shopt";
        foreach (ref option; optionSpecs)
            if (option.builtin == builtinName) names ~= option.name;
        sort(names);
        break;
    case CompletionAction.signal:
        // Same spellings and platform order as kill -l, without trap hooks.
        foreach (item; signalNames()) names ~= "SIG" ~ item.name;
        break;
    case CompletionAction.user: names = completionUserNames(prefix, mem); break;
    case CompletionAction.variable: names = mem.completionVariableNames(prefix); break;
    }
    CompletionCandidate[] matching;
    foreach (name; names)
        if (name.startsWith(prefix)) matching ~= CompletionCandidate(name, path);
    return matching;
}

string[] completionUserNames(string prefix, Memory mem) {
    mem.requireImpure("Account database lookups");
    setpwent();
    scope (exit) endpwent();
    string[] matches;
    while (auto account = getpwent()) {
        auto name = account.pw_name.fromStringz();
        if (name.startsWith(prefix)) matches ~= name.idup;
    }
    return matches;
}

// The reference's AdjustArg keeps each run of break characters in a
// separate word, including the literal break characters themselves.
string[] completionLegacyWords(string[] argv, string breaks = ":=") {
    string[] words;
    foreach (arg; argv) {
        size_t begin;
        foreach (i, ch; arg) {
            if (!i) continue;
            if ((breaks.indexOf(arg[i - 1]) >= 0) != (breaks.indexOf(ch) >= 0)) {
                words ~= arg[begin .. i];
                begin = i;
            }
        }
        words ~= arg[begin .. $];
    }
    return words;
}

// osh/string_ops.py:ShellQuoteB, used on the command line before the
// reconstructed line is encoded as a J8 string.
string quoteCompletion(string candidate) {
    string quoted;
    foreach (char ch; candidate) {
        if (ch == '\r') quoted ~= "<INVALID CR>";
        else if (ch == '\n') quoted ~= "<INVALID NEWLINE>";
        else {
            if (" `~!$&*()[]{}\\|;'\"<>?".indexOf(ch) >= 0) quoted ~= '\\';
            quoted ~= ch;
        }
    }
    return quoted;
}

string[] completionProcedureNames(Memory mem) {
    bool[string] seen;
    foreach (name; mem.builtins.shellFunctions.keys) seen[name] = true;
    void addFrame(Frame frame) {
        foreach (name, cell; frame.cells) {
            if (cell.value.kind == ValueKind.procValue || invokableObject(cell.value))
                seen[name] = true;
        }
    }
    // Completion considers the current and global variable namespaces even
    // when a definition is shadowed or an enclosing caller is still active.
    addFrame(mem.currentFrame);
    if (mem.globalFrame !is mem.currentFrame) addFrame(mem.globalFrame);
    auto names = seen.keys;
    sort(names);
    return names;
}

CompletionCandidate[] completionCommands(string prefix, Memory mem) {
    CompletionCandidate[] matching;
    foreach (name; completionBuiltinNames() ~ mem.aliases.keys ~ completionProcedureNames(mem) ~ completionKeywords.split())
        if (name.startsWith(prefix)) matching ~= CompletionCandidate(name);
    foreach (name; completionPaths(prefix, false, true))
        matching ~= CompletionCandidate(name, true);
    bool defined;
    auto path = mem.configuredPath(&defined);
    if (defined) foreach (directory; path.split(":")) if (directory.length) {
        import std.string : lastIndexOf;
        foreach (entry; completionPaths(directory ~ "/" ~ prefix, false, true)) {
            auto name = entry[cast(size_t)(entry.lastIndexOf('/') + 1) .. $];
            if (name.startsWith(prefix)) matching ~= CompletionCandidate(name);
        }
    }
    return matching;
}

version (Posix) unittest {
    import yshd.jobs : ChildState;
    import yshd.program : completeInteractiveLine, executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram("complete -A stopped resume; complete -j choose; compgen -j", mem);
    assert(mem.lastStatus == 1);
    auto live = mem.jobs.add([101], 101, true, ["running"]);
    auto pipeline = mem.jobs.add([201, 202], 201, true, ["left", "right"]);
    pipeline.states[0] = ChildState.stopped;
    mem.jobs.add([301], 301, false, ["private"]);
    mem.jobs.add([401], 401, true, ["exited"]).states[0] = ChildState.done;
    mem.jobs.add([501], 501, true, ["consumed"]).consumed = true;
    executeProgram("compgen -A job; compgen -A stopped", mem);
    assert(mem.lastStatus == 1); // One stage is still running.
    pipeline.states[1] = ChildState.done;
    executeProgram("compgen -A stopped; compgen -j -P '%' 2", mem);
    assert(mem.lastStatus == 0);
    assert(completeInteractiveLine("resume %", 8, mem) == ["resume %2 "]);
    assert(completeInteractiveLine("choose %1", 9, mem) == ["choose %1 "]);
    assert(mem.jobs.signalTarget("%1") == 101);
    assert(mem.jobs.signalTarget("%2") == 201);
    live.states[0] = ChildState.done;
    assert(!completeInteractiveLine("choose %1", 9, mem).length);
    mem.jobs = mem.jobs.forSubprogram();
    assert(!completeInteractiveLine("resume %", 8, mem).length);
    output.rewind();
    assert(output.readln() == "%1\n");
    assert(output.readln() == "%2\n");
    assert(output.readln() == "%2\n");
    assert(output.readln() == "%2\n");
    assert(output.readln() == "");
}

version (Posix) unittest {
    import yshd.program : completeInteractiveLine, executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram(`
        complete -A signal choose
        compgen -A signal -X '*2' -P 'send=' SIGUSR
        compgen -A signal SIGEXIT
    `, mem);
    assert(mem.lastStatus == 1);
    assert(completeInteractiveLine("choose SIGTER", 13, mem) == ["choose SIGTERM "]);
    output.rewind();
    assert(output.readln() == "send=SIGUSR1\n");
    assert(output.readln() == "");
}

version (Posix) unittest {
    import core.sys.posix.dlfcn : dlclose;
    import yshd.program : completeInteractiveLine, executeProgram;
    import yshd.terminal_editor : openReadline;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram("complete -A binding key; compgen -b accept-line", mem);
    if (auto library = openReadline()) {
        scope (exit) dlclose(library);
        assert(mem.lastStatus == 0);
        assert(completeInteractiveLine("key beginning-of-l", 18, mem) == ["key beginning-of-line "]);
        executeProgram("compgen -A binding nonexistent-readline-function", mem);
        assert(mem.lastStatus == 1);
        output.rewind();
        assert(output.readln() == "accept-line\n");
        assert(output.readln() == "");
    } else assert(mem.lastStatus == 1);
}

version (Posix) unittest {
    import yshd.program : completeInteractiveLine, executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram(`
        my_test_var=42
        complete -W 'mycommand' -E
        complete -W 'alpha' mycommand
    `, mem);
    // core/completion_test.py:RootCompleterTest. The cursor can be in the
    // middle of a physical line. No closing delimiter or space is implied.
    foreach (line; ["echo $my_test", "echo _${my_test", "echo ${u:-$my_test",
            "echo \"$my_test", "echo \"${#my_test", "echo \"${u:-$my_test",
            "echo \"$((PWD +my_test", "echo \"$(( $my_test", "echo > $my_test"]) {
        assert(completeInteractiveLine(line ~ "later", line.length, mem) == [line ~ "_var"], line);
    }
    foreach (line; ["echo '$my_test", "echo \\$my_test", "echo \"\\$my_test",
            "echo '$(mycomm", "echo # $my_test", "echo $$my_test"])
        assert(!completeInteractiveLine(line, line.length, mem).length, line);
    foreach (opening; ["echo $(", "echo `", "echo \"$("]) {
        auto line = opening ~ "mycomm";
        assert(completeInteractiveLine(line, line.length, mem) == [opening ~ "mycommand "], line);
        line = opening ~ "mycommand a";
        assert(completeInteractiveLine(line, line.length, mem) == [line ~ "lpha "], line);
    }
    output.rewind();
    assert(output.readln() == "");
}

version (Posix) unittest {
    import yshd.program : executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram(`
        state=before
        suggest() { state=after; echo foo; echo bar; }
        describe() { printf '%s|%s|%s|%s|%s' "$1" "$2" "$3" "$COMP_LINE" "$COMP_POINT"; }
        compgen -C suggest b
        echo "$state"
        compgen -C describe 'a; echo bad'
        complete -C describe pick
        compexport -c 'pick red gr'
        complete -W 'one two' pick other
        complete -o nospace -W 'three four' other
        complete -p pick other
        complete -p unknown
    `, mem);
    assert(mem.lastStatus == 1);
    output.rewind();
    assert(output.readln() == "foo\n");
    assert(output.readln() == "bar\n");
    assert(output.readln() == "before\n");
    assert(output.readln() == "compgen|a; echo bad|||0\n");
    assert(output.readln() == "\"pick red pick|gr|red|pick red gr|11 \"\n");
    auto first = output.readln();
    auto second = output.readln();
    assert(first == "complete -W 'one two' pick\n");
    assert(second == "complete -o nospace -W 'three four' other\n");
    assert(output.readln() == "");
    auto replay = File.tmpfile();
    auto fresh = new Memory(replay, File.tmpfile());
    executeProgram(first ~ second ~ "compexport -c 'pick t'\ncompexport -c 'other f'\n", fresh);
    replay.rewind();
    assert(replay.readln() == "\"pick two \"\n");
    assert(replay.readln() == "\"other four\"\n");
    assert(replay.readln() == "");
}

version (Posix) unittest {
    import std.stdio : File;
    import yshd.program : executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram(`
        load() { complete -F suggest pick; return 124; }
        suggest() {
            local cur prev
            compadjust -s cur prev
            COMPREPLY=("found:$prev:$cur")
        }
        unchanged() { COMPREPLY=(ignored); return 124; }
        complete -F load pick
        compexport -c 'pick --choose=green'
        complete -F unchanged -W 'stay' pick
        compexport -c 'pick '
    `, mem);
    output.rewind();
    assert(output.readln() == "\"pick found:--choose:green \"\n");
    assert(output.readln() == "\"pick stay \"\n");
    assert(output.readln() == "");
}
