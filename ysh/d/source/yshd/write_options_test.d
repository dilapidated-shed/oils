module yshd.write_options_test;

version (unittest) {
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.value : YshTypeError;

    unittest {
        import yshd.write_options : writeOutput;
        import yshd.value : UsageError;
        import std.exception : assertThrown;
        assert(writeOutput(["--sep=,", "--end=!", "--json=false", "--j8=0", "-nF", "a", "b"], null) == "a,b!");
        assert(writeOutput(["--sep=", "-n1", "a", "b"], null) == "ab");
        assert(writeOutput(["--", "--sep=,"], null) == "--sep=,\n");
        assertThrown!UsageError(writeOutput(["--json=maybe"], null));
        assertThrown!UsageError(writeOutput(["--separate=,"], null));
    }

    private string contents(File file) {
        file.flush();
        file.rewind();
        string result, line;
        while ((line = file.readln()).length) result ~= line;
        return result;
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            write a b (sep ↦ ',', end ↦ '!')
            write --sep -- a b
            write -- a b (sep=',')
            write --json -n --sep _ -- a b (sep ↦ ':', n ↦ false, json ↦ false)
            write -- a b (n ↦ true, end ↦ 'ignored', json ↦ true)
            write a --end b (sep ↦ '/', j8 ↦ true)
            builtin write -- --sep --end (; …{sep: ':'})
            var calls = 0
            func tick(s) { setglobal calls += 1; return (s) }
            write a b (sep=tick('.'), sep ↦ tick('!'))
            assert [calls === 2]
        `, mem);
        assert(mem.lastStatus == 0 && contents(mem.errorFile) == "");
        auto result = contents(mem.outputFile);
        assert(result == "a,b!a--b\na,b\na:b\n\"a\"\n\"b\"\"a\"/\"--end\"/\"b\"\n--sep:--end\na!b\n", result);
    }

    unittest {
        foreach (suffix; ["(unknown=true)", "('x')", "()", "[sep=never()]", "{ echo never }"]) {
            auto mem = new Memory(File.tmpfile(), File.tmpfile());
            mem.options.set("parse_bracket", true);
            executeProgram("write a b " ~ suffix, mem);
            assert(mem.lastStatus == 2 && contents(mem.outputFile) == "", suffix);
            assert(contents(mem.errorFile).indexOf("write") >= 0, suffix);
        }
        foreach (option; ["sep=true", "end=1", "json='false'", "j8=0", "n=null"]) {
            auto mem = new Memory(File.tmpfile(), File.tmpfile());
            try {
                executeProgram("write a b (" ~ option ~ ")", mem);
                assert(false, option);
            } catch (YshTypeError error) {
                assert(error.msg.indexOf("write: ") == 0 && contents(mem.outputFile) == "", option);
            }
        }
    }
}
