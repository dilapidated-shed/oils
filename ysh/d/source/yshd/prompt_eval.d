module yshd.prompt_eval;

import core.stdc.time : time, strftime, tm;
import core.sys.posix.pwd : getpwuid;
import core.sys.posix.time : localtime_r;
import core.sys.posix.unistd : geteuid, gethostname;
import std.conv : to;
import std.exception : ErrnoException;
import std.file : FileException;
import std.string : fromStringz, indexOf, lastIndexOf, replace, startsWith, toStringz;

import yshd.help_data : sourceVersionBytes;
import yshd.program : Errexit, ShellExit;
import yshd.state : Memory;
import yshd.value : WordExpansionFailure, YshError;

private string promptError(string message) {
    return "<Error: " ~ message ~ "> ";
}

private string promptTime(string format) {
    auto now = time(null);
    tm local;
    if (localtime_r(&now, &local) is null) return "";
    auto pattern = format.toStringz();
    char[] buffer = new char[128];
    while (buffer.length <= 1 << 20) {
        auto length = strftime(buffer.ptr, buffer.length, pattern, &local);
        if (length) return buffer[0 .. length].idup;
        buffer.length *= 2;
    }
    return "";
}

private string promptDirectory(Memory mem) {
    auto directory = mem.workingDirectory;
    bool defined;
    auto home = mem.promptHome(&defined);
    if (defined && (directory == home || (directory.startsWith(home) && directory[home.length] == '/')))
        return "~" ~ directory[home.length .. $];
    return directory;
}

private string quotePromptData(string text) {
    return text.replace("\\", "\\\\").replace("`", "\\`");
}

private string promptSubstitution(char code, string argument, Memory mem, string language) {
    enum versionText = sourceVersionBytes[0 .. sourceVersionBytes.indexOf('\n')];
    if (mem.pureEvaluation && "$uhHAD".indexOf(code) >= 0)
        mem.requireImpure("Host prompt lookups");
    switch (code) {
    case '$': return geteuid() == 0 ? "#" : "$";
    case 'u':
        auto user = geteuid();
        if (auto entry = getpwuid(user)) return entry.pw_name.fromStringz().idup;
        return "<ERROR: Couldn't determine user name for uid " ~ to!string(user) ~ ">";
    case 'h':
    case 'H':
        char[256] name;
        if (gethostname(name.ptr, name.length) != 0) return "";
        auto hostname = name.ptr.fromStringz();
        auto dot = hostname.indexOf('.');
        return (code == 'h' && dot >= 0 ? hostname[0 .. dot] : hostname).idup;
    case 's': return language;
    case 'v': return versionText[0 .. versionText.lastIndexOf('.')];
    case 'V': return versionText;
    case 'A': return promptTime("%H:%M");
    case 'D': return promptTime(argument.length ? argument : "%X");
    case 'w': return promptDirectory(mem);
    case 'W': return mem.workingDirectory[mem.workingDirectory.lastIndexOf('/') + 1 .. $];
    case 'a': return "\a";
    case 'e': return "\x1b";
    case 'r': return "\r";
    case 'n': return "\n";
    case '\\': return "\\";
    default: return promptError("\\" ~ code ~ " is invalid or unimplemented in $PS1");
    }
}

/// The typed IO method exposes the raw prompt substitution.
string promptValue(char code, Memory mem) {
    if (code == 'D') return promptError(r"\D{} not in promptVal()");
    return promptSubstitution(code, "", mem, mem.helpBuiltin.shellLanguage);
}

// This byte lexer follows frontend/lexer_def.py's PS1_DEF. The replacement
// phase runs before shell interpolation. Escape dollars introduced by prompt
// values such as the directory so they cannot become parameter expansions.
private string replacePromptEscapes(string source, Memory mem, string language) {
    enum unbalanced = "Unbalanced \\[ and \\]";
    auto nul = source.indexOf('\0');
    if (nul >= 0) source = source[0 .. nul];
    string result;
    size_t nonprinting;
    for (size_t i; i < source.length; ++i) {
        auto ch = source[i];
        if (ch != '\\' || i + 1 >= source.length) {
            result ~= ch;
            continue;
        }
        auto code = source[i + 1];
        if (code >= '0' && code <= '7') {
            uint byteValue;
            for (size_t count; count < 3 && i + 1 < source.length; ++count) {
                auto digit = source[i + 1];
                if (digit < '0' || digit > '7') break;
                byteValue = byteValue * 8 + (digit - '0');
                ++i;
            }
            result ~= cast(char)byteValue;
        } else if (code == '[') {
            ++nonprinting;
            ++i;
            result ~= '\x01';
        } else if (code == ']') {
            if (!nonprinting) return promptError(unbalanced);
            --nonprinting;
            ++i;
            result ~= '\x02';
        } else if (code == 'D' && i + 2 < source.length && source[i + 2] == '{') {
            auto start = i + 3;
            auto end = source[start .. $].indexOf('}');
            if (end < 0) result ~= ch;
            else {
                result ~= promptSubstitution(code, source[start .. start + end], mem, language)
                    .replace("$", "\\$");
                i = start + end;
            }
        } else if ("adehHjlnrstT@AuvVwW!#$\\".indexOf(code) >= 0) {
            auto value = promptSubstitution(code, "", mem, language);
            if ("uhHwW".indexOf(code) >= 0) value = quotePromptData(value);
            result ~= value.replace("$", "\\$");
            ++i;
        } else {
            result ~= ch;
        }
    }
    return nonprinting ? promptError(unbalanced) : result;
}

private struct ActivePrompt {
    Memory memory;
    string source;
}
private ActivePrompt[] activePrompts;

/// osh/prompt.py:Evaluator.EvalPrompt for a parameter conversion. The caller
/// supplies the owning parser's plugin word context and syntax diagnostics.
string evaluatePrompt(string source, Memory mem, string delegate(string) parseAndEvaluate, string language = "osh") {
    foreach (active; activePrompts)
        if (active.memory is mem && active.source == source) return "<Runtime error: Recursive prompt expansion>";
    activePrompts ~= ActivePrompt(mem, source);
    auto status = mem.lastStatus;
    auto pipeline = mem.pipelineStatus;
    auto processSubs = mem.processSubStatus;
    auto epoch = mem.commandSubEpoch;
    auto subStatus = mem.commandSubLastStatus;
    auto checksSubStatus = mem.options.get("command_sub_errexit");
    auto regex = mem.regexMatch;
    mem.pipelineStatus = [];
    mem.processSubStatus = [];
    mem.regexMatch = null;
    scope (exit) {
        activePrompts[$ - 1] = ActivePrompt.init;
        --activePrompts.length;
        mem.lastStatus = status;
        mem.pipelineStatus = pipeline;
        mem.processSubStatus = processSubs;
        // The reference restores $? but still records that the word ran a
        // substitution. Assignment-only commands then use the restored status.
        if (!checksSubStatus && mem.commandSubEpoch != epoch) mem.commandSubLastStatus = status;
        else {
            mem.commandSubEpoch = epoch;
            mem.commandSubLastStatus = subStatus;
        }
        mem.regexMatch = regex;
    }

    auto interpolation = replacePromptEscapes(source, mem, language);
    auto nul = interpolation.indexOf('\0');
    if (nul >= 0) interpolation = interpolation[0 .. nul];
    string result;
    try { result = parseAndEvaluate(interpolation); }
    catch (Errexit error) {
        auto message = error.diagnostic.length ? error.diagnostic : "Command failed with status " ~ to!string(error.status);
        result = "<Runtime error: " ~ message ~ ">";
    } catch (WordExpansionFailure error) {
        throw error;
    } catch (YshError error) {
        result = "<Runtime error: " ~ error.msg ~ ">";
    } catch (ErrnoException error) {
        result = "<I/O error: " ~ error.msg ~ ">";
    } catch (FileException error) {
        result = "<I/O error: " ~ error.msg ~ ">";
    } catch (ShellExit control) {
        if (control.status != 130) throw control;
        result = "<Ctrl-C>";
    }
    return result.replace("\x01", "").replace("\x02", "");
}

unittest {
    import std.stdio : File;
    import yshd.program : evaluateDoubleQuotedExpression;
    import yshd.value : Value;

    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    string interpolate(string source) { return evaluateDoubleQuotedExpression(source, mem); }
    mem.setGlobal("word", Value.str("literal"));
    mem.setGlobal("HOME", Value.str("/home/test"));
    mem.workingDirectory = "/home/test/$word";
    assert(evaluatePrompt(r"\w $word \[\033\]x\045\555\000suffix", mem, &interpolate) ==
        "~/$word literal \x1bx%m");
    assert(evaluatePrompt(r"\]bad\[", mem, &interpolate) == "<Error: Unbalanced \\[ and \\]> ");
    assert(promptValue('D', mem) == r"<Error: \D{} not in promptVal()> ");
    assert(promptValue('/', mem) == r"<Error: \/ is invalid or unimplemented in $PS1> ");
    mem.workingDirectory = r"/home/test/`$word\name";
    assert(promptValue('w', mem) == r"~/`$word\name");
    assert(promptValue('W', mem) == r"`$word\name");

    mem.lastStatus = 7;
    mem.pipelineStatus = [2, 5];
    mem.commandSubEpoch = 9;
    mem.commandSubLastStatus = 5;
    assert(evaluatePrompt("$? $(exit 42):$?", mem, &interpolate) == "7 :42");
    assert(mem.lastStatus == 7 && mem.pipelineStatus == [2, 5]);
    assert(mem.commandSubEpoch == 10 && mem.commandSubLastStatus == 7);
    assert(evaluatePrompt("$((1 / 0))", mem, &interpolate) == "<Runtime error: Divide by zero>");

    string nested(string source) {
        return evaluatePrompt(source, mem, &interpolate);
    }
    assert(evaluatePrompt("repeat", mem, &nested) == "<Runtime error: Recursive prompt expansion>");
    assert(evaluatePrompt("repeat", mem, &interpolate) == "repeat");
}
