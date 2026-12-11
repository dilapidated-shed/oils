module yshd.completion;

import std.algorithm : min, sort;
import std.conv : to;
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
    aliases, builtins, command, directory, exported, file, procedure, keyword, user, variable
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
    }
}

final class CompletionSpec {
    CompletionOptions options;
    CompletionAction[] actions;
    YshProc callback;
    string wordSource, prefix, suffix, filter;
    bool hasWords, hasFilter, externalAction;

    this() { options = new CompletionOptions; }
}

private CompletionAction actionByName(string name) {
    switch (name) {
    case "alias": return CompletionAction.aliases;
    case "builtin": return CompletionAction.builtins;
    case "command": return CompletionAction.command;
    case "directory": return CompletionAction.directory;
    case "export": return CompletionAction.exported;
    case "file": return CompletionAction.file;
    case "function": return CompletionAction.procedure;
    case "keyword": return CompletionAction.keyword;
    case "user": return CompletionAction.user;
    case "variable": return CompletionAction.variable;
    default: throw new UsageError("complete: unsupported action " ~ name);
    }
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
            return args[i++];
        }
        foreach (char ch; flag[1 .. $]) {
            switch (ch) {
            case 'D': fallback = true; break;
            case 'E': first = true; break;
            case 'W': spec.wordSource = argument(ch); spec.hasWords = true; break;
            case 'P': spec.prefix = argument(ch); break;
            case 'S': spec.suffix = argument(ch); break;
            case 'X': spec.filter = argument(ch); spec.hasFilter = true; break;
            case 'C': argument(ch); spec.externalAction = true; break;
            case 'F':
                auto name = argument(ch);
                auto value = mem.builtins.shellFunctions.find(name);
                spec.callback = null;
                if (value !is null && value.kind == ValueKind.procValue)
                    spec.callback = cast(YshProc)value.callableValue;
                if (spec.callback is null || !spec.callback.shellCompatible)
                    throw new UsageError("complete: shell function " ~ name ~ " not found");
                break;
            case 'o': spec.options.set(argument(ch), flag[0] == '-', "complete"); break;
            case 'A': spec.actions ~= actionByName(argument(ch)); break;
            case 'a': spec.actions ~= CompletionAction.aliases; break;
            case 'c': spec.actions ~= CompletionAction.command; break;
            case 'd': spec.actions ~= CompletionAction.directory; break;
            case 'e': spec.actions ~= CompletionAction.exported; break;
            case 'f': spec.actions ~= CompletionAction.file; break;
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
    if (!spec.actions.length && !spec.hasWords && spec.callback is null && !spec.externalAction &&
            !spec.options.defaultFiles && !spec.options.fallbackDirectories)
        throw new UsageError("complete: no actions defined in completion");
    return spec;
}

CompletionCandidate[] completionActionCandidates(CompletionAction action, string prefix, Memory mem) {
    if (action == CompletionAction.command) return completionCommands(prefix, mem);
    string[] names;
    bool path;
    final switch (action) {
    case CompletionAction.command: assert(0);
    case CompletionAction.aliases: names = mem.aliases.keys; break;
    case CompletionAction.builtins: names = completionBuiltinNames(); break;
    case CompletionAction.directory: names = completionPaths(prefix, true); path = true; break;
    case CompletionAction.exported: names = mem.completionExportNames(); break;
    case CompletionAction.file: names = completionPaths(prefix, false); path = true; break;
    case CompletionAction.procedure: names = completionProcedureNames(mem); break;
    case CompletionAction.keyword: names = completionKeywords.split(); break;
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
