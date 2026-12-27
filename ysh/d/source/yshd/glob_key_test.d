module yshd.glob_key_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.file : chdir, getcwd, mkdir, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;
    import std.string : indexOf;
    import std.uuid : randomUUID;
    import yshd.options : ShellOptions;
    import yshd.program : evaluateShellWords, executeProgram, sourceTokenReport, syntaxTreeText;
    import yshd.state : Memory;
    import yshd.value : FatalRuntimeError, Value;

    unittest {
        import std.file : exists;
        auto directory = buildPath(tempDir(), "grease-glob-status-" ~ randomUUID().toString());
        mkdir(directory);
        scope (exit) rmdirRecurse(directory);
        auto previous = getcwd();
        chdir(directory);
        scope (exit) chdir(previous);
        mkdir("sub");
        write("sub/nested.txt", "");
        write("top.txt", "");
        write("top.md", "");
        write("10", "");
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.setShellVar("GLOBIGNORE", Value.str("*.txt"));
        assert(evaluateShellWords("top.* sub/*", mem) == ["top.md", "sub/nested.txt"]);
        mem.options.set("failglob", true);
        executeProgram("echo *.missing; echo command=$?\n" ~
            "for x in *.missing; do echo unexpected; done; echo loop=$?\n" ~
            "a=(old); a=(new *.missing); echo array=$?:${a[0]}\n" ~
            "declare -a a=(*.missing); echo declared=$?:${a[0]}\n" ~
            "echo x >zz-*-xx; echo redirect=$?\n" ~
            "echo x >& 1*; echo descriptor=$?\n", mem);
        output.rewind();
        foreach (expected; ["command=1", "loop=1", "array=1:old", "declared=1:old", "redirect=1", "descriptor=1"])
            assert(output.readln() == expected ~ "\n", expected);
        assert(output.readln().length == 0 && !exists("zz-*-xx"));
    }

    unittest {
        auto directory = buildPath(tempDir(), "grease-path-star-" ~ randomUUID().toString());
        mkdir(directory);
        scope (exit) rmdirRecurse(directory);
        auto previous = getcwd();
        chdir(directory);
        scope (exit) chdir(previous);
        foreach (name; ["a.txt", "b c.txt", "-option.txt", "a.other", "✱a.log", "*a.log", "other.log"])
            write(name, "data");

        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram("write -- ✱.txt", mem);
        output.rewind();
        assert(output.readln() == "a.txt\n");
        assert(output.readln() == "b c.txt\n");
        assert(output.readln().length == 0);
        assert(evaluateShellWords("{a,b}✱.txt", mem) == ["a.txt", "b c.txt"]);
        assert(evaluateShellWords("-✱.txt", mem).length == 0);
        assert(evaluateShellWords("./-✱.txt", mem) == ["./-option.txt"]);
        assert(evaluateShellWords(`'✱.txt' "✱.txt" \✱.txt`, mem) == ["✱.txt", "✱.txt", "✱.txt"]);
        mem.setShellVar("piece", Value.str("✱"));
        assert(evaluateShellWords("$piece.txt", mem) == ["✱.txt"]);
        assert(evaluateShellWords("$piece✱.log", mem) == ["✱a.log"]);
        mem.setShellVar("piece", Value.str("*"));
        assert(evaluateShellWords("$piece✱.log", mem) == ["*a.log"]);
        mem.options.set("no_parse_word_join", false);
        assert(evaluateShellWords("'✱'✱.log", mem) == ["✱a.log"]);
        assert(evaluateShellWords("'*'✱.log", mem) == ["*a.log"]);
        mem.options.set("noglob", true);
        assert(evaluateShellWords("✱.txt", mem) == ["✱.txt"]);
        mem.options.set("noglob", false);
        assert(evaluateShellWords("✱.absent", mem).length == 0);
        mem.options.set("nullglob", false);
        assert(evaluateShellWords("✱.absent", mem) == ["✱.absent"]);
        mem.options.set("failglob", true);
        assertThrown!FatalRuntimeError(evaluateShellWords("✱.absent", mem));

        // The legacy word evaluator sends literal operators through IFS splitting.
        auto legacy = new Memory();
        assert(evaluateShellWords("b✱.txt", legacy) == ["b c.txt"]);
        assert(evaluateShellWords("'✱'✱.log", legacy) == ["✱a.log"]);
    }

    unittest {
        auto options = new ShellOptions(true);
        auto source = `echo prefix✱.txt \✱ '✱'`;
        auto tree = syntaxTreeText(source, options);
        assert(tree.indexOf("Lit_PathStar") >= 0 && tree.indexOf("✱") >= 0);
        assert(tree.indexOf("Lit_EscapedChar") >= 0);
        auto report = sourceTokenReport(source, options, "[ -c flag ]", false);
        assert(report.output.indexOf("Lit_PathStar") >= 0);
        assert(report.output.indexOf("Lit_EscapedChar") >= 0);
    }
}
