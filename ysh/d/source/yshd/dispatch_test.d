module yshd.dispatch_test;

version (unittest) {
    import std.stdio : File;
    import yshd.state : Cell, Memory;
    import yshd.program : executeProgram;
    import yshd.printf_osh : runPrintf;
    import yshd.value : UsageError, Value, ValueKind, YshError;

    private string contents(File file) {
        file.rewind();
        string text, line;
        while ((line = file.readln()).length) text ~= line;
        return text;
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram("f() { return -2; }; f; echo === $? !== ~==", mem);
        assert(contents(mem.outputFile) == "=== 254 !== ~==\n");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram(`
            shopt -s expand_aliases
            alias say='echo say ' a='A ' b='B'
            say say a b a
            say "a" b
            say a \
                a b a
            show() { echo "$arg"; }
            alias call_show=show
            arg=outer
            arg='inner value' call_show
            echo "$arg"
        `, mem);
        auto output = contents(mem.outputFile);
        assert(output == "say echo say A B a\nsay a b\nsay A A B a\ninner value\nouter\n", output);
        assert(!mem.aliasExpansionStack.length);
        import yshd.expr : ParseError;
        import std.exception : assertThrown;
        assertThrown!ParseError(executeProgram("alias bad=';; echo wrong'\nbad", mem));
        assert(!mem.aliasExpansionStack.length);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram("type -t exit break return continue {", mem);
        assert(mem.lastStatus == 0 && contents(mem.outputFile) ==
            "keyword\nkeyword\nkeyword\nkeyword\nkeyword\n");
        mem.outputFile = File.tmpfile();
        executeProgram("{ echo group; }; echo {", mem);
        assert(contents(mem.outputFile) == "group\n{\n");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram(`
            echo() { builtin echo function "$@"; }
            echo local
            command echo native
            builtin echo builtin
            prefix=command
            $prefix echo 'literal; false'
            prefix=''
            $prefix command echo empty
            command() { builtin echo replacement; }
            command echo ignored
            builtin command echo bypass
        `, mem);
        assert(contents(mem.outputFile) == "function local\nnative\nbuiltin\nliteral; false\nempty\nreplacement\nbypass\n");
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            var calls = 0
            func argument() { setglobal calls += 1; return (42) }
            proc consume (; value) { assert [value === 42] }
            runproc consume (argument())
            invoke --proc consume (argument())
            assert [calls === 2]
            builtin cd / { assert [calls === 2] }
            command cd / { assert [calls === 2] }
            var text = ''
            builtin read --all (&text) <<< input
            assert [text === b'input\n']
        `, mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        import yshd.value : FatalRuntimeError;
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram(`
            status() { return "$1"; }
            boolstatus status 0 && echo yes
            boolstatus status 1 || echo no
            builtin boolstatus -- echo 'literal; false'
            boolstatus boolstatus false || echo nested
            boolstatus false (42); echo status=$?
        `, mem);
        assert(contents(mem.outputFile) == "yes\nno\nliteral; false\nnested\nstatus=2\n");
        bool aborted;
        try {
            executeProgram("boolstatus status 3 || echo unreachable", mem);
        } catch (FatalRuntimeError error) {
            aborted = error.status == 3 && error.sourceSpan.offset == "boolstatus ".length;
        }
        assert(aborted);
        assert(contents(mem.outputFile) == "yes\nno\nliteral; false\nnested\nstatus=2\n");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        assert(runPrintf(["%s %d\\n", "value", "42"], mem) == 0);
        assert(runPrintf(["[%*s]\\n", "-3", "x"], mem) == 0);
        assert(runPrintf(["\\000\\101%s", "tail"], mem) == 0);
        assert(runPrintf(["%b", "a\\7b\\cignored"], mem) == 0);
        assert(contents(mem.outputFile) == "value 42\n[x]\n\0Ataila\x07b");
        // All format fields are checked before writing, including later ones.
        mem.outputFile = File.tmpfile();
        bool failed;
        try { runPrintf(["prefix %s %f", "x", "1.0"], mem); }
        catch (UsageError error) { failed = true; }
        assert(failed && contents(mem.outputFile) == "");
        assert(runPrintf(["-v", "broken[", "%s", "value"], mem) == 2);
        executeProgram("i=1; declare -a values; printf -v 'values[i++]' %s 'kept text'", mem);
        assert(mem.wordVariable("i") == "2");
        assert(mem.get("values").shellContainer.get("1").stringValue == "kept text");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.initializeShellEnvironment();
        executeProgram("export DISPATCH_TEST_VALUE=first; DISPATCH_TEST_VALUE=second", mem);
        assert(mem.childEnvironment().get("DISPATCH_TEST_VALUE").stringValue == "second");
        executeProgram("export -n DISPATCH_TEST_VALUE", mem);
        assert(!mem.childEnvironment().contains("DISPATCH_TEST_VALUE"));
        assert(mem.wordVariable("DISPATCH_TEST_VALUE") == "second");
        executeProgram("unset DISPATCH_TEST_VALUE; PATH=/chosen/path", mem);
        assert(mem.getEnv("PATH") == "/chosen/path");
        executeProgram("unset PATH", mem);
        assert(mem.getEnv("PATH", "missing") == "missing");
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram(`
            DPORT_ALLEXPORT_BEFORE=old
            set -a
            DPORT_ALLEXPORT_TEXT=value
            DPORT_ALLEXPORT_TEXT+=!
            declare +x DPORT_ALLEXPORT_DECLARE=declared
            DPORT_ALLEXPORT_LIST=(one two)
            DPORT_ALLEXPORT_INDEX[0]=first
            var DPORT_ALLEXPORT_TYPED = 'typed'
            readonly DPORT_ALLEXPORT_READONLY=kept
            read DPORT_ALLEXPORT_READ <<< raw
            set +a
            DPORT_ALLEXPORT_AFTER=new
        `, mem);
        auto env = mem.childEnvironment();
        assert(env.get("DPORT_ALLEXPORT_TEXT").stringValue == "value!");
        assert(env.get("DPORT_ALLEXPORT_DECLARE").stringValue == "declared");
        foreach (suffix; ["BEFORE", "LIST", "INDEX", "TYPED", "READONLY", "READ", "AFTER"])
            assert(!env.contains("DPORT_ALLEXPORT_" ~ suffix), suffix);
        assert(mem.getShellAssignmentCell("DPORT_ALLEXPORT_LIST").exported);
        assert(!mem.getShellAssignmentCell("DPORT_ALLEXPORT_INDEX").exported);
        executeProgram("shopt -s strict_array; set -a", mem);
        bool rejected;
        try { executeProgram("DPORT_ALLEXPORT_BAD=(one)", mem); }
        catch (YshError error) { rejected = error.status == 1; }
        assert(rejected);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        executeProgram(`
            set -- 'a b' '' 'c:d'
            IFS=''
            printf '<%s>\n' L$@R L$*R
            IFS=:
            printf '[%s]\n' $@ $* "$@" "$*"
            for item in $@; do printf '(%s)\n' "$item"; done
            set -- '' '' ''
            printf '<%s>\n' L$@R L$*R
            IFS=ç:
            set -- a b
            printf '<%s>\n' "$*" "${*}"
        `, mem);
        auto actual = contents(mem.outputFile);
        assert(actual == "<La b>\n<c:dR>\n<La b>\n<c:dR>\n" ~
            "[a b]\n[c]\n[d]\n[a b]\n[c]\n[d]\n[a b]\n[]\n[c:d]\n[a b::c:d]\n" ~
            "(a b)\n(c)\n(d)\n<L>\n<R>\n<L>\n<R>\n<açb>\n<açb>\n", actual);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile(), File.tmpfile());
        executeProgram(`
            set -- retained
            set +
            echo "[$*]"
            set + -v one two
            echo "[$*]"
            set - +
            echo "[$*]"
            set + -
            echo "[$*]"
        `, mem);
        auto actual = contents(mem.outputFile);
        assert(actual == "[retained]\n[one two]\n[+]\n[]\n", actual);
        assert(!mem.options.get("verbose"));

        mem.outputFile = File.tmpfile();
        executeProgram("DPORT_SET_QUOTE=$'[a\\tb\\n]'; set", mem);
        import std.string : indexOf;
        assert(contents(mem.outputFile).indexOf("DPORT_SET_QUOTE=$'[a\\tb\\n]'\n") >= 0);
    }

    version (Posix) unittest {
        import std.string : startsWith;
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        foreach (name; ["NATIVE_ENV_ORDER_Z", "NATIVE_ENV_ORDER_M", "NATIVE_ENV_ORDER_A"])
            mem.baseEnvironment.erase(name);
        mem.initializeShellEnvironment();
        executeProgram(`
            dump() { NATIVE_ENV_ORDER_Z=inner NATIVE_ENV_ORDER_A=last /usr/bin/env; }
            NATIVE_ENV_ORDER_Z=outer NATIVE_ENV_ORDER_M=middle dump
        `, mem);
        string[] actual;
        output.rewind();
        string line;
        while ((line = output.readln()).length) {
            if (line.startsWith("NATIVE_ENV_ORDER_")) actual ~= line;
        }
        assert(actual == ["NATIVE_ENV_ORDER_Z=inner\n", "NATIVE_ENV_ORDER_M=middle\n", "NATIVE_ENV_ORDER_A=last\n"]);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        mem.initializeShellEnvironment();
        auto env = mem.baseEnvironment;
        env.set("NATIVE_ENV_STRING", Value.str("kept"));
        env.set("NATIVE_ENV_EMPTY", Value.str(""));
        env.set("NATIVE_ENV_NULL", Value.nullValue());
        env.set("NATIVE_ENV_INTEGER", Value.integer(42));
        env.set("NATIVE_ENV_BOOLEAN", Value.boolean(false));
        env.set("NATIVE_ENV_LIST", Value.list([Value.str("not exported")]));
        env.set("NATIVE_ENV_DICT", Value.dict());
        auto child = mem.childEnvironment();
        assert(child.get("NATIVE_ENV_STRING").stringValue == "kept");
        assert(child.contains("NATIVE_ENV_EMPTY") && child.get("NATIVE_ENV_EMPTY").stringValue == "");
        foreach (name; ["NATIVE_ENV_NULL", "NATIVE_ENV_INTEGER", "NATIVE_ENV_BOOLEAN", "NATIVE_ENV_LIST", "NATIVE_ENV_DICT"])
            assert(!child.contains(name));
        assert(env.get("NATIVE_ENV_NULL").kind == ValueKind.nullValue);
        assert(env.get("NATIVE_ENV_INTEGER").integerValue == 42);
        assert(env.get("NATIVE_ENV_LIST").listValue.length == 1);

        // GetEnv fills exported cells first, then overlays only ENV strings.
        mem.options.set("no_exported", false);
        auto exported = new Cell(Value.str("exported"));
        exported.exported = true;
        mem.globalFrame.cells.set("NATIVE_ENV_SHADOW", exported);
        env.set("NATIVE_ENV_SHADOW", Value.nullValue());
        assert(mem.childEnvironment().get("NATIVE_ENV_SHADOW").stringValue == "exported");
        env.set("NATIVE_ENV_SHADOW", Value.str("overlay"));
        assert(mem.childEnvironment().get("NATIVE_ENV_SHADOW").stringValue == "overlay");
        mem.options.set("env_obj", false);
        assert(mem.childEnvironment().get("NATIVE_ENV_SHADOW").stringValue == "exported");
        assert(!mem.childEnvironment().contains("NATIVE_ENV_STRING"));
        mem.options.set("env_obj", true);
        bool scalarRejected;
        try { mem.getEnv("NATIVE_ENV_NULL"); }
        catch (YshError error) { scalarRejected = true; }
        assert(scalarRejected);
    }
}
