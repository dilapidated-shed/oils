module yshd.composition_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : evaluate, validateExpression, ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram, syntaxTreeText;
    import yshd.state : Memory;
    import yshd.value : YshTypeError;

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            func add1(x) { return (x + 1) }
            func twice(x) { return (x × 2) }
            func area(w, h; scale=1) { return (scale × w × h) }
            var pipeline = add1 ≫ twice
            var ring = twice ∘ add1
            var sides = [6, 7]
            assert [pipeline(3) === 8]
            assert [3 ▷ ring === 8]
            assert [3 ▷ add1 ▷ twice === twice(add1(3))]
            assert [3 ▷ twice ≫ add1 === 7]
            assert [3 ▷ (twice ∘ add1) ≫ str === '8']
            assert [1 + 2 × 3 ▷ twice === 14]
            assert [6 ▷ area(7; scale=2) === 84]
            assert [area(…sides) === 42]
            assert [6 ▷ area(…[7]; …{scale: 2}) === 84]
            assert [(area ≫ str)(6, 7; scale=2) === '84']
            assert [sides ▷ identity ▷ len === 2]
            assert [['a', '', 'b c'] ▷ join('|') === 'a||b c']
            assert [(str ∘ len)(sides) === '2']
            assert [3 ▷ identity ▷ identity === 3]
            assert [false and (0 ▷ 42) === 0 or true]
            assert [16 >> 2 === 4]
            assert [2 * 3 === 6]
            assert [area(...sides) === 42]
            assert [((area ≫ str) ≫ len)(6, 7; scale=2) === 2]
            assert [(area ≫ (str ≫ len))(6, 7; scale=2) === 2]
            var calls = []
            func log(x) {
              call calls->append(x)
              return (x)
            }
            func pack(x, y) { return ([x, y]) }
            func choose() {
              call calls->append('callee')
              return (pack)
            }
            var result = log('input') ▷ choose()(log('extra'))
            assert [calls === ['input', 'callee', 'extra']]
            assert [result === ['input', 'extra']]
        `, mem);
        assertThrown!YshTypeError(evaluate("1 ▷ 3", mem));
        assertThrown!YshTypeError(evaluate("len ≫ 0", mem));
        assertThrown!YshTypeError(evaluate("len(…3)", mem));
        assertThrown!ParseError(validateExpression("len ∘ str ≫ len"));
        assertThrown!ParseError(validateExpression("3 ▷"));
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            func dec(x) { return (x - 1) }
            func inc(x) { return (x + 1) }
            var current = dec
            var step = current ≫ inc
            setvar current = inc
            write -- $[5 ▷ step] $[5 ▷ current]
            write -- '▷' '∘' '≫' '×' '…'
        `, mem);
        output.rewind();
        foreach (expected; ["5", "6", "▷", "∘", "≫", "×", "…"])
            assert(output.readln() == expected ~ "\n");
        assert(output.readln().length == 0);
    }

    unittest {
        auto tree = syntaxTreeText("var y = f(…xs) × 2 ▷ g ≫ h\nvar z = h ∘ g",
            new ShellOptions(true));
        foreach (name; ["Expr_ValuePipe", "Expr_Then", "Expr_Compose", "Expr_Multiply", "…"])
            assert(tree.indexOf(name) >= 0, tree);
    }
}
