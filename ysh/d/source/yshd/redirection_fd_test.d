module yshd.redirection_fd_test;

version (unittest) {
    import std.stdio : File;
    import std.conv : to;
    import yshd.program : executeProgram, ShellExit;
    import yshd.state : Memory;

    private string contents(File file) {
        file.flush();
        file.rewind();
        string result;
        while (!file.eof()) result ~= file.readln();
        return result;
    }

    unittest {
        import std.file : exists, readText, remove, tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;
        import yshd.expr : ParseError;
        import yshd.value : Value;
        import std.exception : assertThrown;
        auto path = buildPath(tempDir(), "grease-d-redirect-word-" ~ randomUUID().toString());
        scope (exit) if (exists(path)) remove(path);
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        mem.setShellVar("path", Value.str(path));
        executeProgram(`
            echo x=1>"$path"
            echo +1>>"$path"
            echo x\ 1>>"$path"
            echo "x"1>>"$path"
            echo $(printf x)1>>"$path"
            echo 100>>"$path"
            echo literal 99>>"$path"
            echo continued 1\
>>"$path"
            echo 1\
2>>"$path"
        `, mem);
        enum expected = "x=1\n+1\nx 1\nx1\nx1\n100\ncontinued\n12\n";
        assert(readText(path) == expected);
        assert(contents(output) == "literal\n");
        assertThrown!ParseError(executeProgram(`echo invalid >1>"$path"`, mem));
        assert(readText(path) == expected);
    }

    unittest {
        import std.file : exists, readText, remove, tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;
        import yshd.value : Value;
        auto path = buildPath(tempDir(), "grease-d-redirect-" ~ randomUUID().toString());
        scope (exit) if (exists(path)) remove(path);
        auto output = File.tmpfile();
        auto errors = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, errors);
        mem.setShellVar("path", Value.str(path));
        executeProgram(`
            exec 8<>"$path"
            echo original >&8
            exec 8<&-
            exec 8<>"$path"
            read -u 8 first
            echo "$first"
            echo appended >&8
            exec 8<&-
        `, mem);
        assert(contents(output) == "original\n");
        assert(readText(path) == "original\nappended\n");
        executeProgram(`
            { echo 2; echo error >&2 } &>"$path"
            { echo next; echo last >&2 } &>>"$path"
            echo restored >&2
        `, mem);
        assert(readText(path) == "2\nerror\nnext\nlast\n");
        assert(contents(errors) == "restored\n");
    }

    unittest {
        import std.exception : assertThrown;
        import std.file : exists, readText, remove, tempDir;
        import std.path : buildPath;
        import std.uuid : randomUUID;
        import yshd.value : FatalRuntimeError, Value;
        auto path = buildPath(tempDir(), "grease-d-move-" ~ randomUUID().toString());
        auto restoredPath = path ~ ".restored";
        scope (exit) foreach (file; [path, restoredPath]) if (exists(file)) remove(file);
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.setShellVar("path", Value.str(path));
        mem.setShellVar("restored_path", Value.str(restoredPath));
        executeProgram(`
            exec 7>"$path" 6>"$restored_path"
            echo moved 1>&6 6>&7-
            echo restored >&6
            exec 6>&-
            exec 7>&7-
        `, mem);
        assert(!mem.descriptorFile(7).isOpen && !mem.descriptorFile(6).isOpen);
        assert(readText(path) == "");
        assert(readText(restoredPath) == "moved\nrestored\n");
        executeProgram(`
            exec 7>"$path"
            exec 8>&7- 9>&8-
            echo permanent >&9
        `, mem);
        assert(readText(path) == "permanent\n");
        assert(!mem.descriptorFile(7).isOpen && !mem.descriptorFile(8).isOpen);
        mem.bindDescriptor(10, File.init);
        assertThrown!FatalRuntimeError(executeProgram(": 10>&9-", mem));
        assert(!mem.descriptorFile(9).isOpen && !mem.descriptorFile(10).isOpen);
        executeProgram(": >\"$path.never\" >&file", mem);
        assert(mem.lastStatus == 1 && !exists(path ~ ".never"));
    }

    unittest {
        auto input = File.tmpfile();
        input.write("default\n");
        input.rewind();
        auto output = File.tmpfile();
        auto mem = new Memory(input, output, File.tmpfile());
        executeProgram(`
            {
                read -u 3 first
                read standard
                { read -u 3 inner } 3<<< inner
                read -u 3 second
                echo "$first:$standard:$inner:$second"
            } 3<<EOF
outer-first
outer-second
EOF
        `, mem);
        assert(contents(output) == "outer-first:default:inner:outer-second\n");
        assert(mem.inputFile == input && mem.extraDescriptors.length == 0);
    }

    unittest {
        import std.array : replicate;
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        // A document larger than the pipe buffer must let a command close
        // its unread input. Bare exec can also retain the pipe until a
        // later command closes it.
        auto body = replicate("payload\n", 16_384);
        executeProgram(
            ": <<EOF\n" ~ body ~ "EOF\n" ~
            "exec 3<<EOF\n" ~ body ~ "EOF\n" ~
            "exec 3<&-\n" ~
            "echo continued\n", mem);
        assert(contents(output) == "continued\n");
        assert(!mem.jobs.hasHereInputWriters());
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        // Left-to-right duplication keeps the original open-file description,
        // even after the original shell descriptor is rebound or closed.
        executeProgram(`
            {
                { read -u 4 first; read -u 3 second; echo "$first:$second" } 4<&3 3<<< replacement
                { read -u 4 remaining; echo "$remaining" } 4<&3 3<&-
                read -u 3 last
                echo status=$?
            } 3<<EOF
original
remaining
EOF
        `, mem);
        assert(contents(output) == "original:replacement\nremaining\nstatus=1\n");
        assert(mem.extraDescriptors.length == 0);

        executeProgram(`read -u 8 wrong 8<&2147483646; echo failed=$?`, mem);
        assert(mem.lastStatus == 0 && mem.extraDescriptors.length == 0);
        assert(mem.getCell("wrong") is null);
        executeProgram(`read -u 2147483647 too_high 2147483647<<< ignored; echo range=$?`, mem);
        assert(mem.lastStatus == 0 && mem.getCell("too_high") is null);
        assert(mem.extraDescriptors.length == 0);
        // Error and control-flow unwinding restore the descriptor namespace.
        try { executeProgram(`exit 23 8<<< temporary`, mem); }
        catch (ShellExit stopped) { assert(stopped.status == 23); }
        assert(mem.extraDescriptors.length == 0);
    }

    version (linux) unittest {
        import yshd.process : runExternal;
        auto output = File.tmpfile();
        auto errors = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, errors);
        executeProgram(`
            {
                /usr/bin/cat /dev/fd/3
                /usr/bin/printf external >&4
                echo builtin >&4
            } 3<<< input 4>&1
        `, mem);
        assert(contents(output) == "input\nexternalbuiltin\n", contents(output));
        assert(contents(errors) == "");
        assert(mem.extraDescriptors.length == 0);
        // A later child must not inherit a redirection from the completed
        // command, even when its number collides with a host File descriptor.
        assert(runExternal(["/usr/bin/cat", "/dev/fd/4"], mem) != 0);
    }

    version (linux) unittest {
        import std.exception : assertThrown;
        import yshd.value : UsageError;
        auto output = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, File.tmpfile());
        executeProgram(
            ": {reader}<<< data\n" ~
            "read -u \"$reader\" captured\n" ~
            "echo \"$captured\"\n" ~
            "exec {reader}<&-\n" ~
            "read -u \"$reader\" closed\n" ~
            "echo closed=$?\n" ~
            ": {writer}>&1\n" ~
            "/usr/bin/printf external >&$writer\n" ~
            "exec {writer}>&-\n", mem);
        assert(contents(output) == "data\nclosed=1\nexternal");
        foreach (name; ["reader", "writer"])
            assert(!mem.descriptorFile(to!int(mem.wordVariable(name))).isOpen);
        assertThrown!UsageError(executeProgram("exec {sink}> >(cat)", mem));
        assert(mem.getShellCell("sink") is null);
    }
}
