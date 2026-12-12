module yshd.tuple_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram, parseProgram, syntaxTreeText;
    import yshd.state : Memory, ReturnMode;

    unittest {
        auto options = new ShellOptions(true);
        auto tree = syntaxTreeText("var re = / digit+ /, 3", options);
        assert(tree.indexOf("rhs:(expr.Tuple") >= 0, tree);
        assert(tree.indexOf("left:<Arith_Slash />") >= 0, tree);
        assert(tree.indexOf("left:...0x") >= 0, tree);
        assert(tree.indexOf("Op_LBracket") < 0, tree);
        assert(tree == syntaxTreeText("var re = (/ digit+ /, 3)", options));
        auto list = syntaxTreeText("var re = [/ digit+ /, 3]", options);
        assert(list.indexOf("rhs:(expr.List") >= 0 && list.indexOf("left:...0x") < 0, list);
        auto index = syntaxTreeText("var x = z[1, 2]", options);
        assert(index.indexOf("index:(expr.Tuple") >= 0 && index.indexOf("Arith_Comma") >= 0, index);

        foreach (source; ["setvar x = [1][0], 3", "call f((-1, 3))",
                "var t = {x: 2}, 3", "write -- @[/ digit+ /, 3]",
                "func f() { return ( (/ digit+ /, 3)) }", "var x = (), 3",
                "var y = $(never_run), 2", "var y = $[1, 2], 3",
                "var t = ^\"quoted\", 3", "var t = b'abc' ++ b'def', 3"]) {
            auto text = syntaxTreeText(source, options);
            assert(text.indexOf("expr.Tuple") >= 0 && text.indexOf("...0x") >= 0, source ~ text);
        }
        assert(syntaxTreeText("var x = (()), 3", options).indexOf("...0x") < 0);
        foreach (source; ["var x = 1,", "setvar x = 1,", "call f(),", "= 1,",
                "write -- @[1,]", "case (1,) { (else) { echo never } }"]) {
            assertThrown!ParseError(parseProgram(source, ReturnMode.shell, options), source);
            assertThrown!ParseError(syntaxTreeText(source, options), source);
        }
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var seen = []
            func note(x) { call seen->append(x); return (x) }
            var a,b = note(1), note(2),
            setvar a,b = b,a
            assert [seen === [1,2]]
            assert [a === 2 and b === 1]
            var single = [42,]
            var nested = [single], (a,b)
            assert [nested === [[[42]], [2,1]]]
            func pair() { return ( (2, 1)) }
            case (a,b) { (pair()) { write -- @[a,b,] } }
            try { write -- $[1,2] }
            assert [_error.code === 3]
        `, mem);
        output.rewind();
        assert(output.readln() == "2\n");
        assert(output.readln() == "1\n");
        assert(output.readln().length == 0);
    }
}
