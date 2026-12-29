module yshd.interactive_prompt;

import yshd.func_proc : ProcReturn;
import yshd.program : Errexit, LoopControl, executeProgram, parseProgram;
import yshd.source_report : formatSourceDiagnostic, reportSourceError;
import yshd.state : Memory, ReturnMode, SourcePosition;
import yshd.value : ValueKind, YshError;

/// Both PROMPT_COMMAND and renderPrompt see the previous status. Neither
/// hook owns the command locations or substitution results of the next line.
package struct PromptRegisters {
    private Memory mem;
    private size_t epoch, line;
    private int subStatus;
    private SourcePosition command, operand;
    @disable this(this);

    this(Memory mem) {
        this.mem = mem;
        epoch = mem.commandSubEpoch;
        subStatus = mem.commandSubLastStatus;
        line = mem.currentLine;
        command = mem.currentCommandLocation;
        operand = mem.firstCommandOperandLocation;
        mem.pushRegisters(false);
    }

    ~this() {
        if (mem is null) return;
        mem.popRegisters();
        mem.commandSubEpoch = epoch;
        mem.commandSubLastStatus = subStatus;
        mem.currentLine = line;
        mem.currentCommandLocation = command;
        mem.firstCommandOperandLocation = operand;
    }
}

/// osh/prompt.py:UserPlugin.Run. A command can change variables for PS1
/// or renderPrompt(), but its exit status and matches belong to the hook.
package void runPromptCommand(Memory mem) {
    auto hook = mem.getShellCell("PROMPT_COMMAND");
    if (hook is null || hook.value.kind != ValueKind.stringValue || !hook.value.stringValue.length) return;

    enum label = "[ var 'PROMPT_COMMAND' at ? ]";
    auto source = mem.evalSource(hook.value.stringValue, label);
    // Parse the entire hook before any side effect, including later lines.
    try {
        parseProgram(source, ReturnMode.shell, mem.options);
    } catch (YshError error) {
        reportSourceError(mem, error);
        return;
    }

    auto registers = PromptRegisters(mem);
    try {
        executeProgram(source, mem);
    } catch (ProcReturn) {
        // A return ends this hook. An explicit exit ends the shell.
    } catch (LoopControl control) {
        control.reportProcessBoundary(mem);
    } catch (Errexit control) {
        control.report(mem);
    } catch (YshError error) {
        if (error.sourceSpan.source is null && mem.currentCommandLocation.label == label)
            mem.diagnostic(formatSourceDiagnostic(mem.currentCommandLocation, "fatal: " ~ error.msg));
        else reportSourceError(mem, error, "fatal: ");
    }
}

version (unittest) {
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.program : InteractiveInputLine, ShellExit, executeInteractiveCommand, renderInteractivePrompt;
    import yshd.value : Value;

    private string contents(File file) {
        file.rewind();
        string text, line;
        while ((line = file.readln()).length) text ~= line;
        return text;
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.enableInteractive();
        auto status = executeInteractiveCommand(
            "PROMPT_COMMAND='echo before:$?; [[ other =~ (.)(.) ]]; false'\n" ~
            "[[ ab =~ (.)(.) ]]\n" ~
            "echo after:$? ${BASH_REMATCH[@]}\n" ~
            "( exit 42 )", mem);
        assert(status == 42 && mem.lastStatus == 42);
        assert(contents(mem.outputFile) == "before:0\nbefore:0\nafter:0 ab a b\nbefore:0\nbefore:42\n");
        assert(!contents(mem.errorFile).length);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        mem.options.enableInteractive();
        executeProgram(
            "var count = 0\n" ~
            "var PROMPT_COMMAND = 'setglobal count += 1; try { error inner (code=9) }'\n" ~
            "func renderPrompt(io) { return (str(count)) }\n" ~
            "try { error outer (code=23) }", mem);
        auto error = mem.getCell("_error");
        auto lines = ["if (true) {\n", "  write -- $[_error.code]\n", "}\n", "\n"];
        size_t i;
        string prompts;
        executeInteractiveCommand(null, mem, (bool continuing, string pending) {
            prompts ~= continuing ? ">" : renderInteractivePrompt(mem);
            if (i == lines.length) return InteractiveInputLine(null, true);
            return InteractiveInputLine(lines[i++]);
        });
        assert(prompts == "1>>23", prompts);
        assert(contents(mem.outputFile) == "23\n");
        assert(mem.getCell("_error") is error);
        assert(!contents(mem.errorFile).length);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.enableInteractive();
        mem.lastStatus = 17;
        mem.currentCommandLocation = SourcePosition("outer", 8, "echo prior");
        foreach (command; ["echo skipped\n)", "echo $((1 / 0))", "return 1; echo skipped"]) {
            mem.setGlobal("PROMPT_COMMAND", Value.str(command));
            runPromptCommand(mem);
            assert(mem.lastStatus == 17);
            assert(mem.currentCommandLocation.label == "outer");
        }
        mem.setGlobal("PROMPT_COMMAND", Value.integer(7));
        runPromptCommand(mem);
        assert(!contents(mem.outputFile).length);
        auto diagnostics = contents(mem.errorFile);
        assert(diagnostics.indexOf("[ var 'PROMPT_COMMAND' at ? ]:2:") >= 0, diagnostics);
        assert(diagnostics.indexOf("[ var 'PROMPT_COMMAND' at ? ]:1: fatal: Divide by zero") >= 0, diagnostics);
        mem.setGlobal("PROMPT_COMMAND", Value.str("exit 23"));
        bool exited;
        try { runPromptCommand(mem); }
        catch (ShellExit control) { exited = control.status == 23; }
        assert(exited && mem.lastStatus == 17);
    }
}
