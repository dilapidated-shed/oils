module yshd.backtick_test;

version (unittest) {
    import std.stdio : File;
    import yshd.program : executeProgram, parseProgram;
    import yshd.state : Memory;
    import yshd.value : YshError;

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram(q"SOURCE
printf '<%s>\n' `printf '%s\n' 'two words'`
printf '<%s>\n' "prefix `printf \"%s\" 'two words'` suffix"
printf '<%s>\n' "${unset:-`printf 'a}b'`}"
cat <<END
`printf 'heredoc'`
END
SOURCE", mem);
        output.rewind();
        foreach (line; ["<two>\n", "<words>\n", "<prefix two words suffix>\n", "<a}b>\n", "heredoc\n"])
            assert(output.readln() == line);
        assert(output.readln().length == 0);

        // Do not start executing a malformed child just because its closing
        // backtick was found in an expandable here-document.
        bool rejected;
        try executeProgram(q"SOURCE
cat <<END
`if`
END
SOURCE", mem);
        catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);

        mem.options.set("no_parse_backticks", true);
        rejected = false;
        try parseProgram("echo `printf unwanted`", mem.returnMode, mem.options);
        catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);
    }
}
