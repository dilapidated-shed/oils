module yshd.source_keys_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.string : indexOf;
    import std.stdio : File;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : sourceTokenReport, executeProgram, parseProgram;
    import yshd.state : Memory, ReturnMode;
    import yshd.value : YshError;

    unittest {
        auto options = new ShellOptions(true);
        string tokens(string source) {
            return sourceTokenReport(source, options, "[ -c flag ]", false).output;
        }
        auto report = tokens("var x = 7%start; var y = / %start 'a' ⋆ %end /");
        assert(report.indexOf("Arith_Percent") >= 0 && report.indexOf("Expr_Symbol") >= 0, report);
        assert(report.indexOf("Eggex_ZeroOrMore") >= 0);
        auto cmp = tokens("var x = a is not b; write -- $[a not in b]");
        assert(cmp.indexOf("Node_IsNot") >= 0 && cmp.indexOf("Node_NotIn") >= 0, cmp);
        report = tokens("var x = f(…xs) ▷ g; write -- \"$[x × 2]\" ✱.md");
        foreach (id; ["Expr_Ellipsis", "Expr_ValuePipe", "Expr_Multiply", "Lit_PathStar"])
            assert(report.indexOf(id) >= 0, report);
        report = tokens("var x = $(write -- 'a)b') ▷ str");
        assert(report.indexOf("Eof_RParen") >= 0 && report.indexOf("Expr_ValuePipe") >= 0, report);
        assertThrown!ParseError(tokens("var good = 2; var bad = x ▷"));
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        string continued = "var value = 2\\\n  × 3\n";
        assert(tokens(continued).indexOf("Ignored_LineCont") >= 0);
        executeProgram(continued ~ "assert [value === 6]", mem);
    }

    unittest {
        auto opts = new ShellOptions(true);
        foreach (i, suffix; ["\uFE0E", "\uFE0F", "\u200B", "\u200D"]) {
            auto expected = ["U+FE0E", "U+FE0F", "U+200B", "U+200D"][i];
            foreach (source; ["var x = 2 ×" ~ suffix ~ " 3", "write -- ✱" ~ suffix ~ ".md",
                    "var x = 2 *" ~ suffix ~ " 3", "¬" ~ suffix ~ " false"]) {
                try {
                    parseProgram(source, ReturnMode.shell, opts);
                    assert(false, source);
                } catch (YshError e) {
                    assert(e.status == 2 && e.msg.indexOf(expected) >= 0, e.msg);
                }
            }
            auto output = File.tmpfile();
            auto mem = new Memory(output, File.tmpfile());
            mem.options.set("ysh:all", true);
            executeProgram("write -- '✱" ~ suffix ~ ".md' a¬" ~ suffix ~ "z", mem);
            output.rewind();
            assert(output.readln() == "✱" ~ suffix ~ ".md\n");
            assert(output.readln() == "a¬" ~ suffix ~ "z\n");
        }
    }
}
