module yshd.parse_test;

version (unittest) {
    import std.file : getcwd;
    import std.stdio : File;
    import std.conv : to;
    import yshd.program : parseProgram, executeProgram, ShellExit;
    import yshd.state : Memory;
    import yshd.value : YshError;

    private void rejects(string source) {
        bool rejected;
        try { parseProgram(source); }
        catch (YshError error) { rejected = true; }
        assert(rejected, "accepted invalid source: " ~ source);
    }

    unittest {
        import yshd.expr : ParseError;
        import yshd.options : ShellOptions;
        import std.exception : assertThrown;
        import yshd.state : ReturnMode;
        foreach (code; ["proc p { echo p }", "typed proc p { echo p }", "func f() { return (1) }"]) {
            auto opts = new ShellOptions(false);
            assertThrown!ParseError(parseProgram(code, ReturnMode.shell, opts));
            opts.set(code[0] == 'f' ? "parse_func" : "parse_proc", true);
            parseProgram(code, ReturnMode.shell, opts);
        }
    }

    unittest {
        import yshd.expr : ParseError;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        auto source = `
            func plus_one(return) { return (return + 1) }
            proc save (; var) {
                var case = plus_one(var)
                setglobal saved = case
            }
            save (41)
        `;
        parseProgram(source);
        executeProgram(source, mem);
        assert(mem.get("saved").integerValue == 42);
        rejects("proc p (; true) {}");
        rejects("proc p (; var, var) {}");
        // The parameter is valid. Both branches still share the proc's
        // declaration scope (spec/ysh-user-feedback, case 8).
        bool duplicate;
        try {
            parseProgram(`proc p (; var) {
                if (var === 2) { var tmp = 1 } else { var tmp = 2 }
            }`);
        } catch (ParseError error) {
            duplicate = error.msg == "Variable was already declared: tmp";
        }
        assert(duplicate);
    }

    unittest {
        import std.exception : assertThrown;
        import yshd.expr : ParseError;
        import yshd.options : ShellOptions;
        import yshd.state : ReturnMode;
        auto options = new ShellOptions(true);
        foreach (word; ["abc''", `""abc`, `"a"$HOME`, `$HOME"a"`, "--flag=u'a'",
                "--flag+='a'", "1='a'", "r''abc"]) {
            auto command = "echo " ~ word;
            assertThrown!ParseError(parseProgram(command, ReturnMode.shell, options), command);
        }
        foreach (word; ["''abc", "--flag='a'", "NAME+='a'", "123='a'", "~/'a'",
                "name\\\n='a'", "r'abc'"])
            parseProgram("echo " ~ word, ReturnMode.shell, options);
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        foreach (source; [`echo unreachable; echo ""concatenated`,
                `echo unreachable | echo ""concatenated`,
                "echo unreachable |\n echo \"\"concatenated",
                "echo $(\n echo unreachable\n)\"\"concatenated",
                "echo unreachable; \\\necho \"\"concatenated"])
            assertThrown!ParseError(executeProgram(source, mem), source);
        output.rewind();
        assert(output.readln().length == 0);
    }

    unittest {
        import std.exception : assertThrown;
        import yshd.expr : ParseError;
        import yshd.options : ShellOptions;
        import yshd.state : ReturnMode;
        auto options = new ShellOptions(true);
        foreach (source; [`echo $`, `echo "$"`, `echo "${absent:-$}"`, `echo ${absent:-$}`,
                `echo "\z"`, "cat <<EOF\n$\nEOF\n"])
            assertThrown!ParseError(parseProgram(source, ReturnMode.shell, options), source);
        foreach (source; [`echo '$'`, `echo \$`, `echo "\$"`, `echo $"hello"`, "cat <<'EOF'\n$\nEOF\n"])
            parseProgram(source, ReturnMode.shell, options);
        options.set("no_parse_dollar", false);
        options.set("no_parse_backslash", false);
        foreach (source; [`echo $`, `echo "$"`, `echo ${absent:-$}`, `echo "\z"`])
            parseProgram(source, ReturnMode.shell, options);
        assertThrown!ParseError(parseProgram(`var s = "$"`, ReturnMode.shell, options));
        assertThrown!ParseError(parseProgram(`var s = "\z"`, ReturnMode.shell, options));

        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        foreach (source; [`echo unreachable; echo $`, `echo unreachable | echo $`,
                "echo unreachable |\n echo $", "echo unreachable; \\\necho $"])
            assertThrown!ParseError(executeProgram(source, mem), source);
        output.rewind();
        assert(output.readln().length == 0);
    }

    unittest {
        foreach (source; ["! true >/dev/null", "if ! false >/dev/null 2>&1; then :; fi",
                "! true | false", "! { echo hidden; false; } >/dev/null",
                "! cat >/dev/null <<'EOF'\nliteral $undefined [body]\nEOF\n"])
            parseProgram(source);
        foreach (source; ["!", "! ;", "! true >", "! true |", "! { echo bad;",
                "! cat <<'EOF'\nmissing terminator\n", "! echo $[1 +]"])
            rejects(source);
    }

    unittest {
        import yshd.options : ShellOptions;
        import yshd.state : ReturnMode;
        // The word grammar owns ordinary shell brackets. An unpaired byte
        // must not swallow the next operator, command boundary or here-doc.
        auto source = `
            echo left[ | builtin cat
            echo right] && echo selected
            { echo inner[; echo after; }
            builtin printf '%s\n' '[' ']'
            builtin cat <<EOF
literal[body]
EOF
            [[ x = x ]] && echo conditional
            echo $[1 + 2]
        `;
        parseProgram(source, ReturnMode.shell, new ShellOptions());
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram(source, mem);
        output.rewind();
        string actual;
        while (!output.eof()) actual ~= output.readln();
        assert(actual == "left[\nright]\nselected\ninner[\nafter\n[\n]\nliteral[body]\nconditional\n3\n", actual);

        // Expression and conditional brackets retain structural meaning.
        bool rejected;
        try { parseProgram("echo $[1 +]", ReturnMode.shell, new ShellOptions()); }
        catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);
        rejected = false;
        try { parseProgram("[[ x = x ]", ReturnMode.shell, new ShellOptions()); }
        catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);
    }

    unittest {
        // Unbound names, failed commands and runtime errors must not be
        // evaluated. Both arms and bodies of uncalled functions still parse.
        parseProgram(`
            var x = undefined(1 / 0)
            setvar missing.field[unknown()] = x
            func unused(a=missing()) { return (a + x) }
            proc never { exit 91; source /no/such/file }
            if (unknown()) { false } else { exit 92 }
            while (true) { continue }
            while no_such_command { break }
            for x in (missing()) { echo $x }
            for x in $missing @unknown { echo $x }
            echo "$missing $[missing()] $(no_such_command) ${unknown%/*}"
            write @unknown @[missing()] @(no_such_command)
            var sub = $(no_such_command)
            var quoted = "$(no_such_command) $[unknown()]"
            var words = :| a $[unknown()] $(no_such_command) |
            var empty = :||
            echo "${missing:-$(no_such_command)}"
            true && no_such_command || exit 93
            false ∧ no_such_command ∨ ¬ true
            source /no/such/file
            eval 'var invalid = '
            exit not-a-number
        `);
        rejects("var x = 1 +");
        rejects("setvar 42 = 1");
        rejects("if (false) { var x = 1 + }");
        rejects("if (true) { true } else { var x = [1, }");
        rejects("func unused(a=1 +) { return (a) }");
        rejects("proc unused { echo $[1 +] }");
        rejects("while (false) { var x = }");
        rejects("for x in ([]) { var y = }");
        rejects("echo $(if (false) { var x = })");
        rejects("var x = $(echo $[1 +])");
        rejects("var x = \"$[1 +]\"");
        rejects("var x = :| $[1 +] |");
        rejects("echo ${x:-$[1 +]}");
        rejects("echo \"$(echo $[1 +])\"");
        rejects("true || var x = 1 +");
        rejects("true &&");
        rejects("echo a | | echo b");
        rejects("echo >");
        rejects("echo 'unterminated");
        rejects("if (true) { echo yes");
        rejects("func wrong() { return 42 }");
        rejects("proc wrong { return (42) }");
        rejects("func wrong() { return (1, 2) }");
    }

    version (linux) unittest {
        auto sentinel = File.tmpfile();
        sentinel.write("preserved\n");
        sentinel.flush();
        auto path = "/proc/self/fd/" ~ to!string(sentinel.fileno());
        auto originalDirectory = getcwd();
        parseProgram("echo changed > " ~ path ~ "; true > " ~ path ~
            "; echo $(echo substitution > " ~ path ~ "); cd /; exit 94");
        sentinel.rewind();
        assert(sentinel.readln() == "preserved\n");
        assert(sentinel.readln().length == 0);
        assert(getcwd() == originalDirectory);
        // Opening either redirect here would fail. Neither is opened by -n.
        parseProgram("echo x > /no/such/directory/file; cat < /no/such/file");
    }

    version (linux) unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        foreach (source; ["false", "return 7", ""]) {
            auto script = File.tmpfile();
            script.write(source);
            script.flush();
            auto path = "/proc/self/fd/" ~ to!string(script.fileno());
            mem.lastStatus = 42;
            executeProgram("source '" ~ path ~ "'", mem);
            assert(mem.lastStatus == (source == "false" ? 1 : source.length ? 7 : 0));
        }
        auto exits = File.tmpfile();
        exits.write("exit 23");
        exits.flush();
        bool exited;
        try { executeProgram("source '/proc/self/fd/" ~ to!string(exits.fileno()) ~ "'", mem); }
        catch (ShellExit control) { exited = control.status == 23; }
        assert(exited);
        executeProgram("eval 'false'", mem);
        assert(mem.lastStatus == 1);
        executeProgram("eval ''", mem);
        assert(mem.lastStatus == 0);
        mem.lastStatus = 42;
        executeProgram("eval 'echo status=$?'", mem);
        output.rewind();
        assert(output.readln() == "status=42\n");
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("parse_brace", true);
        mem.options.set("parse_paren", true);
        executeProgram(`
            set -e
            false && echo wrong
            true || echo wrong
            false || echo recovered
            true && echo selected
            false ∧ echo wrong ∨ echo unicode
            true && ! true
            var x = 0
            proc again { setglobal x = x + 1; if (x < 3) { true } else { false } }
            while again { echo $x }
            echo done
        `, mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        string actual;
        while (!output.eof()) actual ~= output.readln();
        assert(actual == "recovered\nselected\nunicode\n1\n2\ndone\n", actual);
        bool exited;
        try { executeProgram("true && false; echo wrong", mem); }
        catch (ShellExit control) { exited = control.status == 1; }
        assert(exited);
        mem.errexit = false;
        executeProgram("var once = 0; while (once < 1) { setvar once += 1; false }", mem);
        assert(mem.lastStatus == 1);
        executeProgram("while false { echo wrong }", mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        // Ordinary shell operators allow a newline before their right side;
        // this is independent of the ... multiline production.
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram(`
            echo streamed |
                builtin cat
            false ||
                echo recovered
            true &&
                # intervening comments and blank lines are allowed

                echo selected
        `, mem);
        output.rewind();
        string actual;
        while (!output.eof()) actual ~= output.readln();
        assert(actual == "streamed\nrecovered\nselected\n", actual);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var a = [8, 16]
            var calls = 0
            func index() { setglobal calls += 1; return (0) }
            setvar a[index()] //= 3
            assert [calls === 1]
            assert [a[0] === 2]
            var empty = :||
            var words = :| a 'b c' |
            assert [len(empty) === 0]
            assert [words[1] === 'b c']
            assert [0b1111_0000 === 240]
            assert [0o1755 === 1005]
            assert [0xffff === 65535]
            assert ['  TRUE ' ~== true]
            assert ['  4_2 ' ~== 42]
            set -u
            echo ${missing:-'default value'}
            var value = 'present'
            echo ${value:-$(setglobal calls = 99)}
            assert [calls === 1]
            echo ${assigned:=fallback}
            assert [assigned === 'fallback']
        `, mem);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            func first(x) { return ('before') }
            func second(x) { return ('after') }
            func rebind() { setglobal first = second; return (null) }
            assert [first(rebind()) === 'before']
            assert [first(null) === 'after']
            proc status { return 42 }
            status
            assert [42 === 42]
            try { false; setglobal unreachable = true }
            assert [_error.code === 1]
            proc caught { try { error 'details' (code=99) } }
            caught
            assert [_error.code === 99]
        `, mem);
        assert(mem.getCell("unreachable") is null);
        assert(!mem.errexit && !mem.options.get("command_sub_errexit"));
    }
}
