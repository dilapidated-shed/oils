module yshd.reflection_test;

version (unittest) {
    import std.stdio : File;
    import std.string : startsWith;
    import yshd.state : Memory;
    import yshd.program : executeProgram;
    import yshd.value : ValueKind;

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var amount = 9
            var saved = null
            proc remember {
                var amount = 41
                setglobal saved = vm.getFrame(-1)
            }
            remember
            var original = ^(var result = amount)
            var bound = bindFrame(original, saved)
            call io->eval(bindFrame(^(setvar amount += 1), saved))
            assert [io->evalToDict(bound) === {result: 42}]
            assert [io->evalToDict(original) === {result: 9}]
            assert [io->evalToDict(bindFrame(bound, vm.getFrame(0))) === {result: 9}]
            assert [dict(saved).amount === 42]
            assert [amount === 9]
            call io->eval(bound, in_captured_frame=true)
            assert [dict(saved).result === 42]
            assert [getVar('result') === null]
            proc check-source (; ; ; block) {
                var rebound = bindFrame(block, saved)
                assert [block.sourceCode() !== null]
                assert [rebound.sourceCode() === block.sourceCode()]
            }
            check-source { echo never-run }
            try { call bindFrame(original, {}) }
            assert [_error.code === 3]
            try { call bindFrame(42, saved) }
            assert [_error.code === 3]
            try { call bindFrame(original) }
            assert [_error.code === 3]
        `, mem);
        assert(mem.currentFrame is mem.globalFrame);
        assert(mem.lastStatus == 0);
    }

    unittest {
        // A rebound command can read a variable in a foreign frame without
        // redirecting its setglobal into that frame's module.
        import yshd.state : Frame;
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        auto caller = mem.globalFrame;
        auto library = new Frame();
        mem.setActiveGlobalFrame(library);
        executeProgram(`
            var result = 0
            var cmd = ^(setglobal result = input)
            proc in-dir (; ; ; block) {
                cd / (; ; block)
                assert [result === 42]
            }
        `, mem);
        auto cmd = mem.get("cmd");
        auto forward = mem.get("in-dir");
        mem.setActiveGlobalFrame(caller);
        mem.declareLocal("cmd", cmd);
        mem.declareLocal("in-dir", forward);
        executeProgram(`
            var input = 42
            var result = 9
            call io->eval(bindFrame(cmd, vm.getFrame(0)))
            in-dir {
                assert [PWD === '/']
                setglobal result += 1
            }
            assert [result === 10]
        `, mem);
        assert(mem.globalFrame is caller && mem.currentFrame is caller);
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var saved = null
            proc make-frame {
                var value = 41
                setglobal saved = vm.getFrame(-1)
            }
            make-frame
            var before = dict(saved)
            call io->evalInFrame(^(setvar value += 1; var added = 'inside'), saved)
            var after = dict(saved)
            assert [before.value === 41]
            assert [after.value === 42]
            assert [after.added === 'inside']
            assert [keys(after) === ['__E__', 'ARGV', 'value', 'added']]
            assert [dict(after.__E__).saved is saved]

            var local = 'caller'
            var result = io->evalToDict(^(var local = 'temporary'; var hidden_ = 42))
            assert [result === {local: 'temporary'}]
            assert [local === 'caller']
        `, mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var root = vm.getFrame(0)
            var marker = 'before'
            try { call io->evalInFrame(^(setvar marker = 'changed'; error stop (code=9)), root) }
            assert [_error.code === 9]
            assert [marker === 'changed']
            assert [keys(dict(vm.getFrame(-1))) === keys(dict(root))]
            try { call vm.getFrame(99999999999999999) }
            assert [_error.code === 3]
            try { call io->evalInFrame(^(echo unexpected), {}) }
            assert [_error.code === 3]
            try { call io->evalToDict(42) }
            assert [_error.code === 3]
            try { call io->evalToDict(^(true), in_captured_frame='yes') }
            assert [_error.code === 3]
        `, mem);
        assert(mem.currentFrame is mem.globalFrame);
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(
            "proc p { write --end '' -- $[vm.getDebugStack()[0].toString()] }\n" ~
            "BINDING=a p\n" ~
            "runproc -- p\n", mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "[ stdin ]:2\n");
        assert(output.readln() == "    BINDING=a p\n");
        assert(output.readln() == "              ^\n");
        assert(output.readln() == "[ stdin ]:3\n");
        assert(output.readln() == "    runproc -- p\n");
        assert(output.readln() == "               ^\n");
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram("builtin pp (42)\ncommand pp [missing]\n", mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "\n");
        assert(output.readln() == "  builtin pp (42)\n");
        assert(output.readln() == "             ^\n");
        assert(output.readln() == "[ stdin ]:1: (Int)   42\n");
        assert(output.readln() == "\n");
        assert(output.readln() == "  command pp [missing]\n");
        assert(output.readln() == "             ^\n");
        assert(output.readln().startsWith("[ stdin ]:2: <Expr 0x"));
    }
}
