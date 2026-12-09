module yshd.crash_dump;

import core.sys.posix.unistd : getpid;
import std.conv : to;
import std.exception : ErrnoException;
import std.path : buildPath;
import std.stdio : File;
import yshd.io_ysh : WriteEncoding, encodeDataValue;
import yshd.state : Memory, SourcePosition;
import yshd.value : FatalRuntimeError, Value, YshDict, YshError, YshTypeError;

void recordCrash(Memory mem, YshError error) {
    if (mem.crashDump is null) return;
    if (cast(FatalRuntimeError)error is null && cast(YshTypeError)error is null) return;
    const span = error.sourceSpan;
    auto location = span.source is null ? mem.currentCommandLocation :
        mem.sourcePosition(span.source, span.offset, span.length);
    mem.crashDump.record(mem, error.msg, location);
}

unittest {
    import std.exception : assertThrown;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram;
    enum source = "g() { local child=leaf; echo $((1 / 0)); }\n" ~
        "f() { local parent=caller; shift; g; }\nf left right\n";
    auto memory = new Memory();
    memory.options = new ShellOptions(false);
    memory.initializeArguments("program", ["base"]);
    memory.registerSource(source, 1, "test-source");
    memory.crashDump = new CrashDump("");
    assertThrown!FatalRuntimeError(executeProgram(source, memory));
    auto report = memory.crashDump.report;
    auto argv = report.get("argv_stack").listValue.items;
    assert(argv.length == 3);
    assert(argv[1].dictValue.get("num_shifted").integerValue == 1);
    assert(argv[1].dictValue.get("argv").listValue.items[0].stringValue == "left");
    auto variables = report.get("var_stack").listValue.items;
    assert(variables[$ - 1].dictValue.get("child").dictValue.get("val").stringValue == "leaf");
    assert(variables[$ - 2].dictValue.get("parent").dictValue.get("val").stringValue == "caller");
    auto debugFrames = report.get("debug_stack").listValue.items;
    assert(debugFrames.length == 2 && debugFrames[0].dictValue.get("func_name").stringValue == "g");
    assert(report.get("error").dictValue.get("source").stringValue == "test-source");
    memory.crashDump.reset();
    assertThrown!ParseError(executeProgram("(echo", memory));
    assert(memory.crashDump.report is null);
}

/// The first fatal error records the interpreter state before scoped frames
/// unwind. Merely enabling ordinary xtrace does not enable these records.
final class CrashDump {
    private string directory;
    private YshDict report;

    this(string directory) { this.directory = directory; }

    void reset() { report = null; }

    void record(Memory mem, string message, SourcePosition location) {
        if (report !is null) return;
        auto error = new YshDict();
        error.set("msg", Value.str(message));
        if (location.lineText.length) {
            error.set("source", Value.str(location.label));
            error.set("line_num", Value.integer(location.line));
            error.set("line", Value.str(location.lineText ~ (location.lineHasNewline ? "\n" : "")));
        }
        Value[] debugFrames;
        foreach_reverse (site; mem.debugStack) {
            if (!site.shellName.length) continue;
            auto frame = new YshDict();
            if (site.sourceFrame) {
                frame.set("type", Value.str("Source"));
                frame.set("source_name", Value.str(site.definitionLabel));
            } else {
                frame.set("type", Value.str("Call"));
                frame.set("func_name", Value.str(site.shellName));
            }
            auto call = site.position;
            frame.set("call_source", Value.str(call.label));
            frame.set("call_line_num", Value.integer(call.line));
            frame.set("call_line", Value.str(call.lineText ~ (call.lineHasNewline ? "\n" : "")));
            debugFrames ~= Value.dictRef(frame);
        }
        report = new YshDict();
        report.set("var_stack", mem.crashVariables());
        report.set("argv_stack", mem.crashArguments());
        report.set("debug_stack", Value.list(debugFrames));
        report.set("error", Value.dictRef(error));
    }

    void write(Memory mem, int status) {
        if (report is null) return;
        auto pid = getpid();
        report.set("status", Value.integer(status));
        report.set("pid", Value.integer(pid));
        auto path = buildPath(directory, to!string(pid) ~ "-osh-crash-dump.json");
        try {
            auto output = File(path, "w");
            output.write(encodeDataValue(Value.dictRef(report), WriteEncoding.j8, 2, false));
            output.close();
        } catch (ErrnoException error) { return; }
        mem.diagnostic("[" ~ to!string(pid) ~ "] Wrote crash dump to " ~ path);
        if (mem.errorFile.isOpen) {
            try { mem.errorFile.flush(); }
            catch (ErrnoException error) {} // The report is already written.
        }
    }
}
