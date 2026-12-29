module yshd.array_assignment_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : ParseError;
    import yshd.program : executeProgram, parseProgram;
    import yshd.state : Memory;
    import yshd.value : FatalRuntimeError;

    private string contents(File file) {
        file.rewind();
        string result, line;
        while ((line = file.readln()).length) result ~= line;
        return result;
    }

    unittest {
        foreach (source; ["a= (one two)", "a=(x) echo invalid", "x=1 a=(x) echo invalid",
                "a[0]=(x)", "a[0]+=(x)"])
            assertThrown!ParseError(parseProgram(source), source);
        foreach (source; ["a=(x); export a", "export a; a=(x)", "export a=(x)"]) {
            auto mem = new Memory(File.tmpfile(), File.tmpfile());
            assertThrown!FatalRuntimeError(executeProgram("shopt -s strict_array; " ~ source, mem), source);
        }
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            a=one c=("$a") d="${c[0]}"
            echo "$d"
            a+=(two)
            var b = a
            a+=("${a[@]}")
            echo "${b[@]}"
            a=(new) c="${b[0]}"
            echo "${b[@]}" "$c"
        `, mem);
        assert(contents(mem.outputFile) == "one\none two one two\nnew new\n");
        assert(contents(mem.errorFile) == "");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            a=([3]=one)
            a[-1]=two
            echo "${a[3]} [${a[-5]}] [$((a[-5]))]"
            echo $?
            unset -v 'a[-5]'
        `, mem);
        assert(mem.lastStatus == 1);
        assert(contents(mem.outputFile) == "two [] [0]\n0\n");
        auto errors = contents(mem.errorFile);
        assert(errors.indexOf("Index -5 out of bounds for array of length 4") >= 0);
        assert(errors.indexOf("a[-5]: Index is out of bounds for array of length 4") >= 0);
        assertThrown!FatalRuntimeError(executeProgram("a[-5]=invalid", mem));
    }
}
