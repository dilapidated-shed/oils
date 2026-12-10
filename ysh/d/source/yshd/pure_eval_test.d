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
