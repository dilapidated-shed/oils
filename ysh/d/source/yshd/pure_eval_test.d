module yshd.pure_eval_test;

version (unittest) {
    import core.sys.posix.unistd : getpid;
    import std.conv : to;
    import std.file : exists, mkdir, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.stdio : File;

    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.value : Value;

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var frame = vm.getFrame
            var identity = vm.id
            var stream = io.stdin
            var saved = [stream]
            var d = {stdin: 'ordinary'}
            assert [evalExpr(^[d.stdin]) === 'ordinary']
            assert [evalExpr(^[len(saved)]) === 1]
        `, mem);
        foreach (expression; ["vm.getFrame(0)", "frame(-1)", "vm.id({})", "identity([])",
                "vm.getDebugStack()", "io.stdin", "get(io, 'stdin')", "stream", "saved[0]"]) {
            executeProgram("try { call evalExpr(^[" ~ expression ~ "]) }\n" ~
                "assert [_error.code === 5]\n", mem);
            assert(!mem.pureEvaluation);
        }
        executeProgram(`
            try { call eval(^(var leak = frame(0))) }
            assert [_error.code === 5]
            assert [type(frame(0)) === 'Frame']
            assert [type(identity({})) === 'Int']
            assert [type(io.stdin) === 'Stdin']
        `, mem);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var saved = [io.stdin]
            var entries = {s: io.stdin, ordinary: 'ok'}
            var lookup = entries=>get
            func ignore(; s, ordinary) { return (0) }
            assert [evalExpr(^[lookup('ordinary')]) === 'ok']
        `, mem);
        foreach (expression; ["entries=>get('s')", "lookup('s')", "'s' ▷ lookup ▷ type",
                "(lookup ≫ type)('s')", "identity(...saved)", "type(...saved)",
                "ignore(; ...entries)", "saved->pop()"]) {
            executeProgram("try { call evalExpr(^[" ~ expression ~ "]) }\n" ~
                "assert [_error.code === 5]\n", mem);
            assert(!mem.pureEvaluation);
        }
        executeProgram(`
            assert [type(lookup('s')) === 'Stdin']
            assert [type(saved->pop()) === 'Stdin']
            assert [len(saved) === 0]
        `, mem);
    }

    unittest {
        auto directory = buildPath(tempDir(), "ysh-d-pure-eval-" ~ to!string(getpid()));
        mkdir(directory);
        scope (exit) rmdirRecurse(directory);
        auto marker = buildPath(directory, "marker");
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.declareLocal("marker", Value.str(marker));
        executeProgram(
            "var redirect = ^( > \"$marker\" )\n" ~
            "call eval(redirect)\n" ~
            "proc descendant { /usr/bin/touch \"$marker\" }\n" ~
            "var command = ^(descendant)\n" ~
            "try { call eval(command) }\n" ~
            "assert [_error.code === 127]\n" ~
            "var ordinary = io->eval\n" ~
            "var indirect = ^(call ordinary(command))\n" ~
            "try { call eval(indirect) }\n" ~
            "assert [_error.code === 127]\n" ~
            "var expression = ^[$(/usr/bin/touch \"$marker\")]\n" ~
            "try { call evalExpr(expression) }\n" ~
            "assert [_error.code === 5]\n" ~
            "var createFile = native.openat\n" ~
            "var nativeExpression = ^[createFile(native.cwd, marker; flags=['write-only', 'create'])]\n" ~
            "try { call evalExpr(nativeExpression) }\n" ~
            "assert [_error.code === 5]\n",
            mem);
        assert(!exists(marker) && !mem.pureEvaluation);
        executeProgram("write -- restored > \"$marker\"\n", mem);
        assert(readText(marker) == "restored\n");
    }
}
