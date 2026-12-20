module yshd.fc_test;

version (unittest) {
    import std.conv : to;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.program : executeProgram;
    import yshd.state : Memory;

    private string contents(File file) {
        file.flush();
        file.rewind();
        string result, line;
        while ((line = file.readln()).length) result ~= line;
        return result;
    }

    private Memory listHistory(string command, int previous = 3) {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        foreach (i; 1 .. previous + 1) mem.history.record("echo " ~ to!string(i) ~ "\n");
        // Interactive input records the submitted line before dispatch.
        mem.history.record(command ~ "\n");
        executeProgram(command, mem);
        return mem;
    }

    unittest {
        string page;
        foreach (i; 5 .. 21) page ~= to!string(i) ~ "\t echo " ~ to!string(i) ~ "\n";
        auto mem = listHistory("fc -l", 20);
        assert(mem.lastStatus == 0 && contents(mem.outputFile) == page);
        assert(contents(mem.errorFile) == "" && mem.history.editorEntries().length == 21);
        assert(contents(listHistory("fc -l", 0).outputFile) == "");
        assert(contents(listHistory("history -d 1; fc -l").outputFile) == "1\t echo 2\n2\t echo 3\n");
    }

    unittest {
        foreach (command; ["fc -l -2", "builtin fc -l -- -2 -1", "command fc -l +2 3",
                           "fc -leignored 2", "fc -e ignored -l 2 3 extra"]) {
            auto mem = listHistory(command);
            assert(mem.lastStatus == 0 && contents(mem.outputFile) == "2\t echo 2\n3\t echo 3\n", command);
        }
        foreach (command; ["fc -lnr 2 3", "fc -ln 3 2", "fc -lrn 3 2", "fc -n -l -1 -2"])
            assert(contents(listHistory(command).outputFile) == "\t echo 3\n\t echo 2\n", command);

        enum huge = "99999999999999999999999999999999999999999";
        assert(contents(listHistory("fc -l -" ~ huge ~ " 1").outputFile) == "1\t echo 1\n");
        assert(contents(listHistory("fc -l 3 " ~ huge).outputFile) == "3\t echo 3\n");
        assert(contents(listHistory("fc -l " ~ huge ~ " 2").outputFile) == "3\t echo 3\n2\t echo 2\n");
    }

    unittest {
        foreach (command; ["fc", "fc -e ignored", "fc -s", "fc -le", "fc -l foo", "fc -l 1 1_0",
                           "fc -l 1 0x2", "fc -l -999999999999x", "shopt -s strict_arg_parse; fc -l 1 2 3"]) {
            auto mem = listHistory(command);
            assert(mem.lastStatus == 2 && contents(mem.outputFile) == "", command);
            assert(contents(mem.errorFile).indexOf("fc: ") >= 0, command);
        }
    }
}
