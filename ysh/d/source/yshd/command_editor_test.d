module yshd.command_editor_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.string : indexOf, split;
    import yshd.command_editor : CommandEditor;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : sourceTokenReport;

    unittest {
        auto state = new CommandEditor("", 0);
        foreach (action; ["replace:write", "word:red", "named:sep", "replace:', '", "word:'light blue'"])
            assert(state.step(action).split("\t")[0] != "refused");
        auto current = state.step("show");
        assert(current.split("\t")[7] == "write red 'light blue' (sep ↦ ', ')");
        assert(state.step("word:two words").split("\t")[0] == "refused");
        assert(state.step("show") == current);
        assert(state.step("undo").split("\t")[7] == "write red (sep ↦ ', ')");
    }

    unittest {
        auto input = "write -- $[toJson([1,2]; space ↦ ";
        // A recovered editing buffer is never a successful strict report.
        assertThrown!ParseError(sourceTokenReport(input, new ShellOptions(true), "editor", false));
        auto editor = new CommandEditor(input, input.length);
        assert(editor.step("close").split("\t")[0] == "refused");
        assert(editor.step("ask").indexOf("Int indentation") >= 0);
        assert(editor.step("replace:0").split("\t")[7] == input ~ "0");
        auto complete = editor.step("close").split("\t")[7];
        assert(complete == input ~ "0)]");
        assert(sourceTokenReport(complete, new ShellOptions(true), "editor", false)
            .output.indexOf("Expr_NamedBind") >= 0);
    }

    unittest {
        auto header = "proc log (;; level=1; block) { echo ok }; ";
        auto value = new CommandEditor(header ~ "log (;; ^(echo later))", header.length);
        assert(value.step("options").split("\t")[8] == "level");
        value.step("named:level");
        assert(value.step("replace:4").split("\t")[7] == header ~ "log (; level ↦ 4; ^(echo later))");
        auto extra = "proc log (;; ...rest) { echo ok }; log";
        auto open = new CommandEditor(extra, extra.length);
        assert(open.step("options").split("\t")[8] == "…rest");
        assert(open.step("named:color").split("\t")[0] == "incomplete");
        assert(open.step("replace:'blue'").split("\t")[7] == extra ~ " (color ↦ 'blue')");
    }

    unittest {
        // Identical spellings in different parser contexts must retain
        // different identities, even after redirection masking.
        auto text = "write -- $(write -- x x) >log x";
        auto editor = new CommandEditor(text, text.indexOf("x x") + 2);
        assert(editor.step("replace:'α'").split("\t")[7] == "write -- $(write -- x 'α') >log x");
        assert(editor.step("undo").split("\t")[7] == text);
        auto saved = editor.step("show");
        foreach (action; ["options", "ask", "ask-tool", "examples"]) {
            editor.step(action);
            assert(editor.step("show") == saved);
        }
    }
}
