module yshd.read_builtin_test;

version (unittest) {
    import std.stdio : File;
    import std.conv : to;
    import yshd.read_builtin : runReadBuiltin, runMapfileBuiltin;
    import yshd.state : Memory;
    import yshd.value : Value, ValueKind, UsageError, shellArrayValues;

    private Memory inputMemory(string input) {
        auto file = File.tmpfile();
        file.write(input);
        file.flush();
        file.rewind();
        return new Memory(file, File.tmpfile(), File.tmpfile());
    }

    unittest {
        auto mem = inputMemory("ready\nnext\n");
        mem.setShellVar("unchanged", Value.str("before"));
        foreach (zero; ["0", "0.0", "-0.0", "+0", ".0"]) {
            runReadBuiltin(["-t", zero, "unchanged"], null, false, mem);
            assert(mem.lastStatus == 0 && mem.get("unchanged").stringValue == "before");
        }
        runReadBuiltin(["-s", "-pPROMPT", "line"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("line").stringValue == "ready");
        mem.errorFile.rewind();
        assert(mem.errorFile.readln() == ""); // no prompt on nonterminal input
        runReadBuiltin(["-t", "nan", "line"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("line").stringValue == "next");
        runReadBuiltin(["-t", "0.5", "line"], null, false, mem);
        assert(mem.lastStatus == 1 && mem.get("line").stringValue == ""); // EOF, not timeout
        foreach (bad; ["-1", "garbage", ""]) {
            bool rejected;
            try { runReadBuiltin(["-t", bad], null, false, mem); }
            catch (UsageError error) { rejected = true; }
            assert(rejected);
        }
    }

    unittest {
        import core.sys.posix.unistd : pipe, close;
        int[2] descriptors;
        assert(pipe(descriptors) == 0);
        auto input = File();
        input.fdopen(descriptors[0], "r");
        scope (exit) close(descriptors[1]);
        auto mem = new Memory(input, File.tmpfile(), File.tmpfile());
        runReadBuiltin(["-t0"], null, false, mem);
        assert(mem.lastStatus == 1 && mem.getCell("REPLY") is null);
    }

    unittest {
        import core.sys.posix.unistd : pipe, write, close, alarm;
        import core.sys.posix.signal : SIGALRM;
        import core.time : MonoTime, msecs;
        alarm(5); // Catch a missing poll or an unbounded second read.
        scope (exit) alarm(0);
        int[2] descriptors;
        assert(pipe(descriptors) == 0);
        scope (exit) { close(descriptors[0]); close(descriptors[1]); }
        auto selected = to!string(descriptors[0]);
        auto mem = inputMemory("stdin\n");
        mem.setShellVar("REPLY", Value.str("old"));
        auto start = MonoTime.currTime;
        runReadBuiltin(["-u", selected, "-t.02"], null, false, mem);
        assert(mem.lastStatus == 128 + SIGALRM && mem.get("REPLY").stringValue == "");
        assert(MonoTime.currTime - start >= msecs(19));

        // The writer stays open. Preserve the partial record, including
        // normal field splitting, without waiting for a newline or EOF.
        assert(write(descriptors[1], "a b".ptr, 3) == 3);
        runReadBuiltin(["-t", ".05", "-u", selected, "first", "last"], null, false, mem);
        assert(mem.lastStatus == 128 + SIGALRM);
        assert(mem.get("first").stringValue == "a" && mem.get("last").stringValue == "b");
        assert(write(descriptors[1], "q\0".ptr, 2) == 2);
        runReadBuiltin(["-t.05", "-N3", "-u", selected], null, false, mem);
        assert(mem.lastStatus == 128 + SIGALRM && mem.get("REPLY").stringValue == "q\0");

        // No descriptor ownership change, no buffered lookahead, and no
        // previous timeout leaking into subsequent reads.
        assert(write(descriptors[1], "one:two\n".ptr, 8) == 8);
        runReadBuiltin(["-t1", "-d:", "-u", selected], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("REPLY").stringValue == "one");
        runReadBuiltin(["-N4", "-t1", "-u", selected], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("REPLY").stringValue == "two\n");
        runReadBuiltin(["-t1"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("REPLY").stringValue == "stdin");
    }

    unittest {
        auto mem = inputMemory("one\ntwo\0bytes\nlast");
        runMapfileBuiltin([], mem);
        assert(mem.lastStatus == 0);
        assert(shellArrayValues(mem.get("MAPFILE")) == ["one\n", "two\0bytes\n", "last"]);
        auto stripped = inputMemory("one\n\nlast");
        runMapfileBuiltin(["-t", "lines"], stripped);
        assert(shellArrayValues(stripped.get("lines")) == ["one", "", "last"]);
        runMapfileBuiltin(["-t", "lines"], stripped);
        assert(stripped.lastStatus == 0 && shellArrayValues(stripped.get("lines")).length == 0);
    }

    unittest {
        auto mem = inputMemory("alpha\nbeta\r\nlast");
        runReadBuiltin(["--raw-line"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("_reply").stringValue == "alpha");
        runReadBuiltin(["-r"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("REPLY").stringValue == "beta\r");
        runReadBuiltin(["--raw-line", "--with-eol"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("_reply").stringValue == "last");
        runReadBuiltin(["--raw-line"], null, false, mem);
        assert(mem.lastStatus == 1 && mem.get("_reply").stringValue == "");
    }

    unittest {
        import std.exception : assertThrown;
        auto mem = inputMemory("u'foo'\nb'\\yff'\n\"bad\" extra\nplain\nz\0x\nlast");
        void check(string text, int status) {
            runReadBuiltin(["--raw-line", "--j8"], null, false, mem);
            assert(mem.lastStatus == status && mem.get("_reply").stringValue == text);
        }
        assertThrown!UsageError(runReadBuiltin(["--j8"], null, false, mem));
        assertThrown!UsageError(runReadBuiltin(["--raw-line", "--j8", "--with-eol"], null, false, mem));
        check("foo", 0);
        check("\xff", 0);
        check("\xff", 1);  // Invalid input leaves the destination alone.
        check("plain", 0);
        check("plain", 1);
        check("last", 0);
        check("", 1);
    }

    unittest {
        auto mem = inputMemory("\na\nb\n\nlast");
        runReadBuiltin(["--all-lines", "--with-eol", ":lines"], null, false, mem);
        auto value = mem.get("lines");
        assert(mem.lastStatus == 0 && value.kind == ValueKind.list);
        assert(value.listValue.items.length == 5);
        assert(value.listValue.items[0].stringValue == "\n");
        assert(value.listValue.items[1].stringValue == "a\n");
        assert(value.listValue.items[3].stringValue == "\n");
        assert(value.listValue.items[4].stringValue == "last");
        auto empty = inputMemory("");
        runReadBuiltin(["--all-lines"], null, false, empty);
        assert(empty.get("_reply").listValue.items.length == 0);
        auto noEol = inputMemory("a\nb\n");
        runReadBuiltin(["--all-lines"], null, false, noEol);
        auto lines = noEol.get("_reply").listValue.items;
        assert(lines.length == 2 && lines[0].stringValue == "a" && lines[1].stringValue == "b");
    }

    unittest {
        auto mem = inputMemory("a\\b c  \0next\0tail");
        mem.setShellVar("IFS", Value.str(" "));
        runReadBuiltin(["-0", "first"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("first").stringValue == "a\\b c  ");
        runReadBuiltin(["-r", "-d", "", "second"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("second").stringValue == "next");
        runReadBuiltin(["-0"], null, false, mem);
        assert(mem.lastStatus == 1 && mem.get("REPLY").stringValue == "tail");
    }

    unittest {
        auto mem = inputMemory("one two  three\n\\a\\ b\n");
        runReadBuiltin(["-r", "first", "second"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("first").stringValue == "one");
        assert(mem.get("second").stringValue == "two  three");
        runReadBuiltin(["-r"], null, false, mem);
        assert(mem.get("REPLY").stringValue == "\\a\\ b");
    }

    unittest {
        auto mem = inputMemory("foo\0bar");
        runReadBuiltin(["--num-bytes", "4"], null, false, mem);
        assert(mem.get("_reply").stringValue == "foo\0" && mem.lastStatus == 0);
        runReadBuiltin(["--all"], null, false, mem);
        assert(mem.get("_reply").stringValue == "bar" && mem.lastStatus == 0);
        bool rejected;
        try { runReadBuiltin(["--raw-line", "extraneous"], null, false, mem); }
        catch (UsageError error) { rejected = true; }
        assert(rejected);
    }

    unittest {
        // -n honors the delimiter and splits; -N takes exact bytes and
        // does not split or interpret the line delimiter.
        auto limited = inputMemory("a b c\n");
        runReadBuiltin(["-n", "5", "first", "second", "third"], null, false, limited);
        assert(limited.lastStatus == 0);
        assert(limited.get("first").stringValue == "a");
        assert(limited.get("second").stringValue == "b");
        assert(limited.get("third").stringValue == "c");

        auto exact = inputMemory("a b c\n");
        runReadBuiltin(["-N", "5", "whole", "extra"], null, false, exact);
        assert(exact.lastStatus == 0 && exact.get("whole").stringValue == "a b c");
        assert(exact.get("extra").stringValue == "");
        runReadBuiltin(["-N", "3", "partial"], null, false, exact);
        assert(exact.lastStatus == 1 && exact.get("partial").stringValue == "\n");

        auto delim = inputMemory("abc:def");
        runReadBuiltin(["-rn5", "-d", ":", "part"], null, false, delim);
        assert(delim.lastStatus == 0 && delim.get("part").stringValue == "abc");
        runReadBuiltin(["-N3", "rest"], null, false, delim);
        assert(delim.lastStatus == 0 && delim.get("rest").stringValue == "def");
    }

    unittest {
        // -n counts interpreted characters, not escape introducers.
        auto escaped = inputMemory("a\\b\\c\\d\\e\n");
        runReadBuiltin(["-n", "5"], null, false, escaped);
        assert(escaped.lastStatus == 0 && escaped.get("REPLY").stringValue == "abcde");

        // Backslash-newline consumes neither a character nor the delimiter.
        auto continued = inputMemory("abc\\\ndef\n");
        runReadBuiltin(["-n4"], null, false, continued);
        assert(continued.lastStatus == 0 && continued.get("REPLY").stringValue == "abcd");
    }

    unittest {
        // -a uses an actual BashArray, and -r preserves literal backslashes.
        auto mem = inputMemory("a b c\\ d\n");
        runReadBuiltin(["-a", "array", "ignored"], null, false, mem);
        assert(mem.lastStatus == 0);
        assert(mem.get("array").kind == ValueKind.bashArrayValue);
        assert(shellArrayValues(mem.get("array")) == ["a", "b", "c d"]);
        auto raw = inputMemory("a b c\\ d\n");
        runReadBuiltin(["-ra", "array2"], null, false, raw);
        assert(shellArrayValues(raw.get("array2")) == ["a", "b", "c\\", "d"]);

        auto empty = inputMemory("");
        runReadBuiltin(["-a", "array"], null, false, empty);
        assert(empty.lastStatus == 1 && shellArrayValues(empty.get("array")).length == 0);
    }

    unittest {
        // -u reads a different descriptor without consuming stdin or closing
        // the selected descriptor before a second read.
        auto mem = inputMemory("original\n");
        auto alternate = File.tmpfile();
        alternate.write("alternate\nsecond\n");
        alternate.flush();
        alternate.rewind();
        auto descriptor = to!string(alternate.fileno());
        runReadBuiltin(["-u", descriptor, "one"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("one").stringValue == "alternate");
        runReadBuiltin(["-r", "source"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("source").stringValue == "original");
        runReadBuiltin(["-u", descriptor, "two"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("two").stringValue == "second");
    }

    unittest {
        // The alternate fd must stay owned by Memory for the next read.
        auto mem = inputMemory("left\nright\n");
        runReadBuiltin(["-u", to!string(mem.inputFile.fileno()), "first"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("first").stringValue == "left");
        runReadBuiltin(["-r", "second"], null, false, mem);
        assert(mem.lastStatus == 0 && mem.get("second").stringValue == "right");

        bool invalid;
        try { runReadBuiltin(["-n", "-1"], null, false, mem); }
        catch (UsageError error) { invalid = true; }
        assert(invalid);
        invalid = false;
        try { runReadBuiltin(["-u", "-3"], null, false, mem); }
        catch (UsageError error) { invalid = true; }
        assert(invalid);
    }
}
