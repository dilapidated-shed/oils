module yshd.kill_builtin;

// builtin/process_osh.py:Kill. Signal names and numbers come from the same
// platform table used by trap. Trap's pseudo-events are not signal names.
import core.stdc.errno : errno;
import core.stdc.string : strerror;
import core.sys.posix.signal : kill, SIGTERM;
import std.ascii : toUpper;
import std.conv : to, ConvException;
import std.string : startsWith, strip;
import yshd.state : Memory;
import yshd.traps : signalNames;
import yshd.value : UsageError;

private bool decimal(string text) {
    foreach (c; text) if (c < '0' || c > '9') return false;
    return text.length != 0;
}

private int signalNumber(string text) {
    if (decimal(text)) {
        try { return to!int(text); }
        catch (ConvException error) { throw new UsageError("kill: overflowing signal number " ~ text); }
    }
    char[] upper = text.dup;
    foreach (ref letter; upper) letter = toUpper(letter);
    auto name = upper.idup;
    if (name.startsWith("SIG")) name = name[3 .. $];
    foreach (item; signalNames()) if (item.name == name) return item.number;
    throw new UsageError("kill: got invalid signal name '" ~ text ~ "'");
}

private string translateSignal(string text) {
    int number = signalNumber(text);
    if (!decimal(text)) return to!string(number);
    if (number == 0) return "EXIT";
    if (number > 128) number -= 128;
    foreach (item; signalNames()) if (item.number == number) return item.name;
    throw new UsageError("kill: can't translate number '" ~ text ~ "' to a name");
}

private int signalTarget(string word, Memory mem) {
    if (word.startsWith("%")) return mem.jobs.signalTarget(word);
    auto pid = strip(word, " \t\r\n\v\f");
    const signed = pid.length && (pid[0] == '+' || pid[0] == '-');
    if (decimal(pid[signed ? 1 : 0 .. $])) {
        try { return to!int(pid); }
        catch (ConvException error) {}
    }
    throw new UsageError("kill: got invalid process ID '" ~ word ~ "'");
}

private int sendSignals(string[] words, int number, Memory mem) {
    if (!words.length) throw new UsageError("kill: expects at least one process/job ID");
    foreach (word; words) {
        auto pid = signalTarget(word, mem);
        if (kill(pid, number) != 0) {
            auto saved = errno;
            mem.diagnostic("kill: " ~ word ~ ": " ~ to!string(strerror(saved)));
            return 1;
        }
    }
    return 0;
}

int runKill(string[] words, Memory mem, bool typed = false) {
    if (words.length && words[0].startsWith("-")) {
        auto spec = words[0][1 .. $];
        if (spec.length > 1 || decimal(spec))
            return sendSignals(words[1 .. $], signalNumber(spec), mem);
    }
    if (typed) throw new UsageError("kill: got unexpected typed arguments");
    bool list, hasName, hasNumber;
    string byName, byNumber;
    size_t index;
    while (index < words.length) {
        auto flag = words[index];
        if (flag == "--") { ++index; break; }
        if (flag.length < 2 || flag[0] != '-') break;
        ++index;
        if (flag == "-l" || flag == "-L") list = true;
        else if (flag == "-s" || flag == "-n") {
            if (index == words.length) throw new UsageError("kill: expected argument to " ~ flag);
            if (flag == "-s") {
                hasName = true;
                byName = words[index++];
            } else {
                hasNumber = true;
                byNumber = words[index++];
            }
        } else throw new UsageError("kill: invalid flag " ~ flag);
    }
    if (list) {
        if (index == words.length) {
            foreach (item; signalNames()) mem.outputFile.writef("%2d SIG%s\n", item.number, item.name);
            return 0;
        }
        // Signal listing translates independent operands. Report every bad
        // one, preserving valid results on either side and a failing status.
        int status;
        foreach (word; words[index .. $]) {
            try { mem.outputFile.writeln(translateSignal(word)); }
            catch (UsageError error) {
                mem.diagnostic(error.msg);
                status = 1;
            }
        }
        return status;
    }
    auto number = hasNumber ? signalNumber(byNumber) : SIGTERM;
    if (hasName) number = signalNumber(byName);
    return sendSignals(words[index .. $], number, mem);
}

unittest {
    import std.exception : assertThrown;
    import std.stdio : File;
    import yshd.program : executeProgram;
    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    foreach (item; signalNames()) {
        assert(translateSignal(to!string(item.number + 128)) == item.name);
        assert(signalNumber("Sig" ~ item.name) == item.number);
    }
    assert(translateSignal("0") == "EXIT");
    assertThrown!UsageError(translateSignal("128"));
    assertThrown!UsageError(runKill(["-EXIT", "0"], mem));
    assertThrown!UsageError(runKill(["-0", "4294967296"], mem));
    assertThrown!UsageError(runKill(["-0", "%1"], mem));
    assertThrown!UsageError(runKill(["-s", "TERM"], mem));
    assertThrown!UsageError(runKill(["-s", "", "invalid"], mem));
    assertThrown!UsageError(runKill(["-n", "", "invalid"], mem));
    executeProgram("builtin kill -l 0 SigTerM; kill -L " ~ to!string(SIGTERM + 128), mem);
    output.flush();
    output.rewind();
    assert(output.readln() == "EXIT\n");
    assert(output.readln() == to!string(SIGTERM) ~ "\n");
    assert(output.readln() == "TERM\n");
}

unittest {
    import std.stdio : File;
    foreach (flag; ["-l", "-L"]) {
        auto output = File.tmpfile(), errors = File.tmpfile();
        auto mem = new Memory(output, errors);
        assert(runKill([flag, "TERM", "BAD", "0", "9999", "99999999999999999", "SIGTERM"], mem) == 1);
        output.rewind();
        errors.rewind();
        assert(output.readln() == to!string(SIGTERM) ~ "\n");
        assert(output.readln() == "EXIT\n");
        assert(output.readln() == to!string(SIGTERM) ~ "\n");
        assert(!output.readln().length);
        assert(errors.readln() == "kill: got invalid signal name 'BAD'\n");
        assert(errors.readln() == "kill: can't translate number '9999' to a name\n");
        assert(errors.readln() == "kill: overflowing signal number 99999999999999999\n");
        assert(!errors.readln().length);
    }
}

version (Posix) unittest {
    import std.stdio : File;
    import core.sys.posix.signal : SIGKILL;
    import yshd.program : executeProgram;
    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    executeProgram("fork { sleep 2 }; fork { sleep 2 }; builtin kill -0 $!", mem);
    assert(mem.lastStatus == 0);
    executeProgram("kill -s tErM %-; kill -n " ~ to!string(SIGKILL) ~ " %%; wait %1", mem);
    assert(mem.lastStatus == 128 + SIGTERM);
    executeProgram("wait %2", mem);
    assert(mem.lastStatus == 128 + SIGKILL);
}
