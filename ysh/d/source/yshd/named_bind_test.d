module yshd.named_bind_test;

version (unittest) {
    import std.algorithm : count;
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram, parseProgram, sourceTokenReport, syntaxTreeText;
    import yshd.state : Memory, ReturnMode;

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var seen = []
            func mark(x) { call seen->append(x); return (x) }
            func scale(n; k) { return (n × k) }
            proc check (; n; k) { assert [n === 12 and k === 7] }
            check (k↦mark(7), scale(k ↦ mark(3), …[mark(4)]))
            assert [[7, 3, 4] === seen]
            assert [4 ▷ scale(; k↦3) === scale(4; k=3)]
            proc lazy (;; x) { assert [str(type(x)) === 'Expr'] }
            lazy [x↦mark(8)]
            assert [[7, 3, 4] === seen]
            write -- α↦β '↦'
        `, mem);
        output.rewind();
        assert(output.readln() == "α↦β\n");
        assert(output.readln() == "↦\n");
    }

    unittest {
        auto options = new ShellOptions(true);
        string tokens(string source) {
            return sourceTokenReport(source, options, "[ -c flag ]", false).output;
        }
        foreach (source; ["p (n↦f(k↦'↦'), 2)", "p [n↦f(k↦'↦'), 2] >out",
                "var x = p(n↦f(k↦'↦'), 2)"]) {
            auto report = tokens(source);
            assert(report.count("Expr_NamedBind") == 2, report);
            assert(report.count(`'\xe2\x86\xa6'`) == 3, report);
            auto tree = syntaxTreeText(source, options);
            assert(tree.count(`bind:<Expr_NamedBind "↦">`) == 2, tree);
            assert(tree.indexOf("source_order:[named pos]") >= 0, tree);
        }
        assert(tokens("p (x=1)").indexOf("Arith_Equal") >= 0);
        assert(tokens("write -- a↦b '↦'").indexOf("Expr_NamedBind") < 0);
        foreach (source; ["var x ↦ 1", "setvar x ↦ 1", "func f(x↦1) { return (x) }",
                "call f(1 ↦ 2)", "call f(x ↦)", "p (; n↦)"])
            assertThrown!ParseError(parseProgram(source, ReturnMode.shell, options));
        foreach (suffix; ["\uFE0E", "\uFE0F", "\u200B", "\u200D"]) {
            assertThrown!ParseError(tokens("p (n↦" ~ suffix ~ "1)"));
            assert(tokens("p (n↦'↦" ~ suffix ~ "')").count("Expr_NamedBind") == 1);
        }
    }
}
