module yshd.special_vars_test;

version (unittest) {
    import core.sys.posix.unistd : getppid, getuid, geteuid;
    import std.conv : to;
    import std.exception : assertThrown;
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.value : FatalRuntimeError, Value, ValueKind;

    private Memory emptyEnvironment() {
        auto mem = new Memory(File.tmpfile(), File.tmpfile(), File.tmpfile());
        mem.baseEnvironment.clear();
        return mem;
    }

    unittest {
        auto mem = emptyEnvironment();
        executeProgram("shopt -p -o errexit invalid nounset", mem);
        assert(mem.lastStatus == 2);
        mem.outputFile.rewind();
        assert(mem.outputFile.readln() == "set +o errexit\n");
        assert(!mem.outputFile.readln().length);
        executeProgram("declare -i x=2+3", mem);
        assert(mem.lastStatus == 2 && mem.getCell("x") is null);
        executeProgram("declare +a x=invalid", mem);
        assert(mem.lastStatus == 2 && mem.getCell("x") is null);
        executeProgram("shopt -s ignore_flags_not_impl; declare -i x=2+3", mem);
        assert(mem.lastStatus == 0 && mem.get("x").stringValue == "2+3");
        executeProgram("readonly +", mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        import yshd.expr : ParseError;
        auto mem = emptyEnvironment();
        executeProgram(`
            function array#size { echo "${#a[@]}"; }
            a=(first second)
            array#size
            shopt -s strict_array strict_argv strict_parse_slice
        `, mem);
        mem.outputFile.rewind();
        assert(mem.outputFile.readln() == "2\n");
        assertThrown!FatalRuntimeError(executeProgram("empty=''; $empty", mem));
        assertThrown!FatalRuntimeError(executeProgram(`[[ "${a[@]}" == "${a[@]}" ]]`, mem));
        assertThrown!ParseError(executeProgram(`echo "${a[@]::}"`, mem));
        executeProgram(`echo "${a[@]:1}"`, mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto mem = emptyEnvironment();
        mem.baseEnvironment.set("_", Value.str("inherited"));
        mem.initializeShellEnvironment();
        assert(mem.wordVariable("_") == "");
        executeProgram(`
            set -u
            x='two words'
            : $x
            declare copy=ignored
            _=ignored
            echo "${_}!"
            : "$x"
            echo "$_"
            : before
            ! echo "negated:$_"
            : before
            : first | echo "pipeline:$_"
            ( : child )
        `, mem);
        mem.outputFile.rewind();
        foreach (line; ["words!", "two words", "negated:", "pipeline:"])
            assert(mem.outputFile.readln() == line ~ "\n");
        assert(mem.get("_").stringValue == "pipeline:");
        assert(mem.rawCell("_").value.stringValue == "ignored");
        assert(mem.get("SECONDS").kind == ValueKind.integer);
        assert(mem.get("SECONDS").integerValue >= 0);
        assert(mem.rawCell("SECONDS") is null);
    }

    unittest {
        auto mem = emptyEnvironment();
        mem.initializeShellEnvironment();
        mem.initializeDirectory();
        assert(mem.get("UID").stringValue == to!string(getuid()));
        assert(mem.get("EUID").stringValue == to!string(geteuid()));
        assert(mem.get("PPID").stringValue == to!string(getppid()));
        assert(mem.get("HOSTNAME").stringValue.length);
        assert(mem.get("OSTYPE").stringValue.length);
        assert(mem.get("COMP_WORDBREAKS").stringValue == " \t\n\"'><=;|&(:");
        assert(mem.getCell("PWD").exported);
        assert(mem.wordVariable("SHELLOPTS") == "hashall");
        assert(mem.getCell("SHELLOPTS").readOnly && !mem.getCell("SHELLOPTS").exported);
        executeProgram("set -u; set -o pipefail; set +u", mem);
        assert(mem.wordVariable("SHELLOPTS") == "hashall:pipefail");
        executeProgram("shopt --set xtrace; set -x", mem);
        assert(mem.wordVariable("SHELLOPTS") == "hashall:pipefail:xtrace");
        executeProgram("shopt --unset xtrace; shopt --set nullglob", mem);
        assert(mem.wordVariable("SHELLOPTS") == "hashall:pipefail");
        executeProgram("shopt --set xtrace { shopt --set xtrace }", mem);
        assert(!mem.options.get("xtrace"));
        assert(mem.wordVariable("SHELLOPTS") == "hashall:pipefail");
        assertThrown!FatalRuntimeError(executeProgram("SHELLOPTS=x", mem));
    }

    unittest {
        auto mem = emptyEnvironment();
        mem.baseEnvironment.set("SHELLOPTS", Value.str("custom_xtrace"));
        mem.initializeShellEnvironment();
        mem.initializeDirectory();
        executeProgram("shopt -s xtrace", mem);
        assert(mem.wordVariable("SHELLOPTS") == "custom_xtrace:xtrace");
        executeProgram("set +x", mem);
        assert(mem.wordVariable("SHELLOPTS") == "custom_xtrace");
        assert(mem.getCell("SHELLOPTS").exported);
    }

    unittest {
        auto mem = emptyEnvironment();
        foreach (name; ["UID", "EUID", "PPID"])
            mem.baseEnvironment.set(name, Value.str("spoofed"));
        mem.baseEnvironment.set("HOSTNAME", Value.str("custom-host"));
        mem.baseEnvironment.set("OSTYPE", Value.str("custom-os"));
        mem.initializeShellEnvironment();
        assert(mem.wordVariable("UID") == to!string(getuid()));
        assert(mem.wordVariable("EUID") == to!string(geteuid()));
        assert(mem.wordVariable("PPID") == to!string(getppid()));
        assert(mem.wordVariable("HOSTNAME") == "custom-host");
        assert(mem.wordVariable("OSTYPE") == "custom-os");
    }

    unittest {
        auto mem = emptyEnvironment();
        auto source = "echo one\n" ~
            "for (( i = 0; i < $LINENO; step_line=LINENO, i++ )); do\n" ~
            "  echo $LINENO $i\n" ~
            "  continue\n" ~
            "done\n" ~
            "echo $LINENO $step_line\n";
        mem.registerSource(source, 1, "loop.sh", true);
        executeProgram(source, mem);
        mem.outputFile.rewind();
        foreach (line; ["one\n", "3 0\n", "3 1\n", "6 2\n", ""])
            assert(mem.outputFile.readln() == line);
    }

    unittest {
        foreach (ysh; [false, true]) {
            auto mem = emptyEnvironment();
            auto host = mem.wordVariable("HOSTNAME");
            mem.options.set("ysh:all", ysh);
            mem.baseEnvironment.set("HOSTNAME", Value.str("inherited"));
            mem.baseEnvironment.set("SHELLOPTS", Value.str("custom:nounset"));
            mem.baseEnvironment.set("INHERITED", Value.str("original"));
            mem.initializeShellEnvironment();
            mem.initializeDirectory();
            if (ysh) {
                assert(mem.getCell("SHELLOPTS") is null);
                assert(mem.getCell("PWD") is null);
                assert(mem.wordVariable("HOSTNAME") == host);
                executeProgram(`echo "${INHERITED-unset} $[ENV.INHERITED]"`, mem);
                mem.outputFile.rewind();
                assert(mem.outputFile.readln() == "unset original\n");
            } else {
                assert(mem.wordVariable("HOSTNAME") == "inherited");
                assert(mem.nounset);
                executeProgram(`echo "$INHERITED"; unset INHERITED; echo "${INHERITED-unset}"`, mem);
                mem.outputFile.rewind();
                assert(mem.outputFile.readln() == "original\n");
                assert(mem.outputFile.readln() == "unset\n");
                executeProgram("set +u; set -o pipefail", mem);
                assert(mem.getCell("SHELLOPTS").exported);
                assert(mem.wordVariable("SHELLOPTS") == "custom:pipefail");
            }
        }
    }
}
