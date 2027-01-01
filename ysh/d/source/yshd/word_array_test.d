module yshd.word_array_test;

unittest {
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.value : FatalRuntimeError;

    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    executeProgram(`set +u; echo before "${unset_array[@]}" after`, mem);
    output.rewind();
    assert(output.readln() == "before after\n");
    bool rejected;
    try { executeProgram(`set -u; echo "${unset_array[@]}"`, mem); }
    catch (FatalRuntimeError error) { rejected = true; }
    assert(rejected);
}

version (unittest) {
    import std.stdio : File;
    import std.exception : assertThrown;
    import yshd.state : Memory;
    import yshd.program : executeProgram, parseProgram;
    import yshd.expr : ParseError, validateExpression;
    import yshd.value : YshError;

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram("set -- a\rb c\vd e\ff g\r#h i\r", mem);
        assert(mem.shellArguments == ["a\rb", "c\vd", "e\ff", "g\r#h", "i\r"]);
    }

    unittest {
        import yshd.value : FatalRuntimeError;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            set -u
            suffix=x
            typeset v${suffix}+=one
            typeset v${suffix}+=two
            export e+=first
            export e+=second
            readonly r+=value
            sparse=([4]=saved)
            readonly sparse+=(tail)
        `, mem);
        assert(mem.get("vx").stringValue == "onetwo");
        assert(mem.getCell("e").exported && mem.get("e").stringValue == "firstsecond");
        assert(mem.getCell("r").readOnly && mem.get("r").stringValue == "value");
        auto sparse = mem.getCell("sparse");
        assert(sparse.readOnly && sparse.value.shellContainer.get("4").stringValue == "saved");
        assert(sparse.value.shellContainer.get("5").stringValue == "tail");
        mem.options.set("strict_array", true);
        assertThrown!FatalRuntimeError(executeProgram("export err+=(a b)", mem));
    }

    unittest {
        import yshd.value : FatalRuntimeError;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        enum source = "readonly first=(one 'two words') no_value second=([3]=three)\n" ~
            "builtin readonly -A mapping=([key-with-!]=named)\n" ~
            "export shown=(visible)\n";
        parseProgram(source, mem.returnMode, mem.options);
        executeProgram(source, mem);
        auto first = mem.getCell("first");
        assert(first.readOnly && first.value.shellContainer.find("1").stringValue == "two words");
        assert(mem.getCell("second").value.shellContainer.find("3").stringValue == "three");
        assert(mem.getCell("mapping").value.shellContainer.find("key-with-!").stringValue == "named");
        assert(mem.getCell("shown").exported && mem.getCell("shown").value.shellContainer.find("0").stringValue == "visible");
        assertThrown!FatalRuntimeError(executeProgram("no_value=changed", mem));
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var words = ['one two', 'three']
            var array = %(
                @words
                'literal; value'
                "not | end"
                $(printf '(%s)' 'x')
            )
            assert [array === ['one two', 'three', 'literal; value', 'not | end', '(x)']]
            assert [%() === :||]
            assert [7 % 3 === 1]
        `, mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        foreach (source; ["% (a)", "%(a | b)", "%(a; b)", "%(unclosed", ":| a )"])
            assertThrown!YshError(validateExpression(source));
        // Nested commands are parsed, but their failing operations never run.
        parseProgram("var words = %(literal $(exit 99)); var other = :| $[1 / 0] |");
        assertThrown!YshError(parseProgram("if (false) { var words = %(one; two) }"));
    }

    unittest {
        auto output = File.tmpfile();
        auto error = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, error);
        mem.options.set("ysh:all", true);
        executeProgram(`
            proc run-argv {
                @ARGV
                var lines = $(@ARGV | wc -l)
                printf '%s lines\n' "$lines"
                @ARGV >&2
            }
            run-argv printf '<%s>\n' 'two words' 'literal; text'
            var empty = []
            @empty printf 'empty prefix\n' && printf 'and/or\n'
        `, mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "<two words>\n");
        assert(output.readln() == "<literal; text>\n");
        assert(output.readln() == "2 lines\n");
        assert(output.readln() == "empty prefix\n");
        assert(output.readln() == "and/or\n");
        assert(output.readln() == "");
        error.rewind();
        assert(error.readln() == "<two words>\n");
        assert(error.readln() == "<literal; text>\n");
        assert(error.readln() == "");
        parseProgram("@will_not_be_looked_up | wc -l", mem.returnMode, mem.options);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram(`
            name=AbC
            names=(Aa Bb)
            reference=name
            printf '%s\n' "${name,}" "${name,,}" "${name^}" "${name^^}"
            printf '%s\n' "${names[@],,}" "${!reference^^}"
        `, mem);
        output.rewind();
        foreach (line; ["abC\n", "abc\n", "AbC\n", "ABC\n", "aa\n", "bb\n", "ABC\n"])
            assert(output.readln() == line);
        assert(output.readln() == "");
    }

    unittest {
        auto output = File.tmpfile();
        auto error = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), output, error);
        mem.initializeArguments("osh-d", ["printf", "unexpected output"]);
        executeProgram("@ARGV", mem);
        assert(mem.lastStatus == 127);
        output.rewind();
        assert(output.readln() == "");
        error.rewind();
        assert(error.readln() == "ysh-d: Command '@ARGV' not found (OILS-ERR-100)\n");

        mem.options.set("ysh:all", true);
        foreach (source; ["@ARGV.suffix", "@['true']suffix", "@(printf true)suffix"]) {
            assertThrown!ParseError(parseProgram(source, mem.returnMode, mem.options));
            assertThrown!ParseError(executeProgram(source, mem));
        }
    }
}
