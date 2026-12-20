module yshd.parameter_slice_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import yshd.expr : ParseError;
    import yshd.program : executeProgram, parseProgram;
    import yshd.state : Memory;
    import yshd.value : FatalRuntimeError, UnsetVariableError, Value;

    private Memory shell() {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.initializeArguments("zero", ["one two", "", "three"]);
        return mem;
    }

    private string contents(File file) {
        file.rewind();
        string result, line;
        while ((line = file.readln()).length) result ~= line;
        return result;
    }

    unittest {
        import std.string : indexOf;
        import yshd.program : syntaxTreeText;
        import yshd.value : YshError;

        auto mem = shell();
        mem.setShellVar("markup", Value.str("<μ 'x' & \"y\"> &amp; $(echo hi)"));
        executeProgram(`
            echo "before ${markup|html} after"
            n=-12
            echo ${n %05d}
            n=255
            echo "${n %04X} <${1 %9.3s}>"
            echo "${n%5} ${n%%5*}"
        `, mem);
        assert(contents(mem.outputFile) ==
            "before &lt;μ &#39;x&#39; &amp; &quot;y&quot;&gt; &amp;amp; $(echo hi) after\n" ~
            "-0012\n00FF <      one>\n25 2\n");
        assert(contents(mem.errorFile) == "");

        mem.options.set("ysh:all", true);
        auto tree = syntaxTreeText(`echo ${x|html} "${x %05d}"`, mem.options);
        assert(tree.indexOf(`suffix_op.Static tok:<VOpYsh_Pipe "|"> arg:html`) >= 0, tree);
        assert(tree.indexOf(`suffix_op.Static tok:<VOpYsh_Space " "> arg:"%05d"`) >= 0, tree);
        mem.outputFile = File.tmpfile();
        executeProgram(`var number = 7; echo ${number %03d}`, mem);
        assert(contents(mem.outputFile) == "007\n");
        foreach (source; [`echo ${x|unknown}`, `echo ${x|$(echo html)}`, `echo ${x %d%d}`,
                `echo ${x %*d}`, `echo ${x %d; echo more}`, `echo ${x %(%Y)T}`, `echo ${x %n}`])
            assertThrown!ParseError(parseProgram(source, mem.returnMode, mem.options), source);
        assertThrown!UnsetVariableError(executeProgram(`echo "${missing|html}"`, mem));
        assertThrown!YshError(executeProgram(`echo "${markup %d}"`, mem));
        assert(contents(mem.outputFile) == "007\n");
    }

    unittest {
        auto mem = shell();
        executeProgram(`
            IFS=:
            printf '<%s>\n' "pre${@:0:3}post" "${*:0:3}" "${@: -1}" "${@: -4:1}"
            printf '<%s>\n' before "${@:0:0}" "${@:4}" "${@: -5}" after
            echo "${#@} ${#*} ${#0} ${#1} ${#2} ${#9} ${1:1:2} ${#:-missing} ${!:-missing}"
            argv.show-slice () { printf '<%s>\n' "${@:1:2}"; }
            argv.show-slice 'first arg' '' tail
        `, mem);
        assert(contents(mem.outputFile) ==
            "<prezero>\n<one two>\n<post>\n<zero:one two:>\n<three>\n<zero>\n" ~
            "<before>\n<after>\n3 3 4 7 0 0 ne 3 missing\n<first arg>\n<>\n");
        assert(contents(mem.errorFile) == "");
    }

    unittest {
        auto mem = shell();
        executeProgram(`
            items=([2]='μone' [5]='' [12]='two words')
            ref='items[@]'
            IFS=:
            printf '<%s>\n' "${items[@]:1:2}" "${items[*]:3:2}" "${items[@]: -8:1}"
            printf '<%s>\n' "${!ref:1:2}" "${items[@]: -14}" end
            i=2
            echo "${#items[@]} ${#items[*]} ${#items[i++]} ${#items[7]} $i"
            i=2
            echo "${items[i++]:i-2:2} $i"
            declare -A names=(['a b']='μthree')
            echo "${#names[*]} ${#names['a b']} ${names['a b']: -3:2}"
        `, mem);
        assert(contents(mem.outputFile) ==
            "<μone>\n<>\n<:two words>\n<>\n<μone>\n<>\n<end>\n3 3 4 0 3\non 3\n1 6 re\n");
        assert(contents(mem.errorFile) == "");
        assertThrown!FatalRuntimeError(executeProgram(`echo "${names[@]:0}"`, mem));
        assertThrown!FatalRuntimeError(executeProgram(`echo "${items[@]:0:-1}"`, mem));
    }

    unittest {
        auto mem = shell();
        executeProgram(`
            s='aμ🛞z'
            echo "${#s} ${s:1:2} ${s: -3:-1} ${s:1?1:2:1} ${#missing} ${#missing[@]}"
            echo "x${s:2**100}y" "${s:1:2**100}"
        `, mem);
        assert(contents(mem.outputFile) == "4 μ🛞 μ🛞 μ 0 0\nxy μ🛞z\n");
        mem.nounset = true;
        assertThrown!UnsetVariableError(executeProgram(`echo "${#missing}"`, mem));
        assertThrown!UnsetVariableError(executeProgram(`echo "${9:1}"`, mem));
        foreach (source; [`echo "${#s:0}"`, `echo ${#s-default}`, `echo ${a[0][1]}`])
            assertThrown!ParseError(parseProgram(source, mem.returnMode, mem.options));
    }

    unittest {
        auto mem = shell();
        mem.setShellVar("s", Value.str("ok\xffab"));
        executeProgram(`echo "${s:0:2} ${s: -2} ${#s} <${s:2:1}>"`, mem);
        assert(contents(mem.outputFile) == "ok ab -1 <>\n");
        enum warning = "warning: UTF-8 decode: Bad encoding at offset 2 in string of 5 bytes\n";
        assert(contents(mem.errorFile) == "[ stdin ]:1: " ~ warning ~ "[??? no location ???] " ~ warning);
        mem.options.set("strict_word_eval", true);
        assertThrown!FatalRuntimeError(executeProgram(`echo "${#s}"`, mem));
        assertThrown!FatalRuntimeError(executeProgram(`echo "${s:2:1}"`, mem));
    }
}
