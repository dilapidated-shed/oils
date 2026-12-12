module yshd.composition_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : evaluate, validateExpression, ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram, renderInteractivePrompt, syntaxTreeText;
    import yshd.state : Memory;
    import yshd.value : YshTypeError;

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var seen = []
            func mark(x) { call seen->append(x); return (x) }
            func fail(x) { call seen->append(x); return (1 / 0) }
            func f(x, y; k) { call seen->append('call'); return ([x, y, k]) }
            var result = f(k=mark('k'), mark('x'), ...[mark('y')])
            assert [['x', 'y', 'k'] === result]
            assert [['k', 'x', 'y', 'call'] === seen]
            setvar seen = []
            setvar result = mark('x') ▷ f(k=mark('k'), …[mark('y')])
            assert [['x', 'y', 'k'] === result]
            assert [['x', 'k', 'y', 'call'] === seen]
            setvar seen = []
            try { call f(k=fail('bad'), mark('x'), mark('y')) }
            assert [3 === _error.code]
            assert [['bad'] === seen]
        `, mem);
        auto tree = syntaxTreeText("var v = f(k=a(), b(), c())", mem.options);
        assert(tree.indexOf("source_order:[named pos pos]") >= 0, tree);
        auto ordinary = syntaxTreeText("var v = f(b(), c(), k=a())", mem.options);
        assert(ordinary.indexOf("source_order") < 0, ordinary);
    }

    unittest {
        // Compositions own no module frame. The prompt can still use
        // temporary registers and must restore them after a failed stage.
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            try { error outside (code=13) }
            func a(io) { try { error inner (code=7) }; return ('> ') }
            func b(p) { return (str(_error.code) ++ p) }
            func bad(p) { return (1 / 0) }
            var renderPrompt = a ≫ b
        `, mem);
        auto oldError = mem.getCell("_error");
        auto oldStatus = mem.getCell("_status");
        assert(renderInteractivePrompt(mem) == "7> ");
        executeProgram("setvar renderPrompt = bad ∘ a", mem);
        assert(renderInteractivePrompt(mem).indexOf("Divide by zero") >= 0);
        assert(mem.getCell("_error") is oldError && mem.getCell("_status") is oldStatus);
        executeProgram("assert [13 === _error.code and 13 === _status]", mem);
    }

    unittest {
        import std.array : replicate;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        // Keep the left spine on the heap even for directly written chains.
        enum count = 32768;
        assert(evaluate("'ok'" ~ "▷str".replicate(count), mem).stringValue == "ok");
        assert(evaluate("1" ~ "+1".replicate(count), mem).integerValue == count + 1);
        assert(evaluate("true or (1 / 0) or (1 / 0)", mem).booleanValue);
        assert(!evaluate("false and (1 / 0) and (1 / 0)", mem).booleanValue);
    }

    unittest {
        // Same call order, three different times to resolve the bare name step.
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            func old(x) { return (x + 10) }
            func middle(x) { return (x + 100) }
            func last(x) { return (x × 2) }
            var step = old
            func input() {
              setglobal step = middle
              return (3)
            }
            func swap(x) {
              setglobal step = last
              return (x + 1)
            }
            assert [14 === step(swap(input()))]
            setvar step = old
            assert [14 === (step ∘ swap)(input())]
            setvar step = old
            assert [14 === (swap ≫ step)(input())]
            setvar step = old
            assert [104 === input() ▷ swap ≫ step]
            setvar step = old
            assert [8 === input() ▷ swap ▷ step]
            setvar step = old
            case (8) {
              (input() ▷ swap ▷ step) { write -- selected }
              (else) { write -- wrong }
            }
        `, mem);
        output.rewind();
        assert(output.readln() == "selected\n");
        assert(!output.readln().length);
    }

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
