module yshd.eggex_keys_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.eggex : parseEggex;
    import yshd.expr : ParseError;
    import yshd.pretty : formatSyntaxTree;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    import yshd.syntax_tree : SyntaxNode;
    import yshd.value : YshTypeError;

    unittest {
        SyntaxNode tree;
        foreach (invalid; ["/ /", "/ ; i /", "/ ( ) /", "/ <capture> /",
                "/ <capture as n> /", "/ <capture : int> /", "/ <capture 'a' | as n> /",
                "/ | /", "/ or /", "/ 'a' or /", "/ | | 'a' /", "/ 'a' | or 'b' /"]) {
            assertThrown!ParseError(parseEggex(invalid), invalid);
            assertThrown!ParseError(parseEggex(invalid, null, &tree), invalid);
        }
        foreach (separator; ["|", "or"]) {
            parseEggex("/ " ~ separator ~ " 'a' /", null, &tree);
            assert(formatSyntaxTree(tree, 1024).indexOf("regex:(SQ a)") >= 0);
            parseEggex("/ " ~ separator ~ " 'a' | 'b' /", null, &tree);
            assert(formatSyntaxTree(tree, 1024).indexOf("regex:(re.Alt children:[(SQ a) (SQ b)])") >= 0);
        }
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var choices = / | 'a' or 'b' /
            assert [str(choices) === 'a|b']
            assert ['' !~ choices]
            assert ['x' !~ choices]
            assert ['xa'.search(choices).start(0) === 1]
            assert ['xb'.search(choices).group(0) === 'b']
            assert ['' ~ / '' | 'b' /]
            assert ['' ~ / ( '' ) /]
            var pair = / %start (or 'a' | 'b') <capture | d+ as n: int> %end /
            assert ['42' !~ pair]
            assert ['a' !~ pair]
            var m = 'b42'.search(pair)
            assert [m.group(1) === 'b']
            assert [m.group(2) === 42]
            assert [m.group('n') === 42]
        `, mem);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var choice = / 'a' | 'b' /
            assert ['xxbQ'.trimStart(choice) === 'xxbQ']
            assert ['Qaxx'.trimEnd(choice) === 'Qaxx']
            assert ['bQ'.trimStart(choice) === 'Q']
            assert ['Qa'.trimEnd(choice) === 'Q']
            assert ['f$x'.endsWith(/ '$' /) === false]
            assert ['f$'.endsWith(/ '$' /) === true]
            var p = / %start @choice <capture 'z' as tail> %end /
            assert ['az'.search(p).group(1) === 'z']
            assert ['bz'.search(p).group('tail') === 'z']
            assert ['aQ' !~ p]
            assert ['xbz' !~ p]
            assert ['abba'.leftMatch(/ @choice + /).end(0) === 4]
            assert [b'a\nb'.leftMatch(/ 'b' ; reg_newline /) is null]
        `, mem);
    }

    unittest {
        SyntaxNode tree;
        parseEggex(`/ ⟪ ⊢ 'a' ⋆ ⊣ ⟫ /`, null, &tree);
        auto rendered = formatSyntaxTree(tree, 1024);
        foreach (key; ["Eggex_InputStart", "Eggex_LineStart", "Eggex_ZeroOrMore",
                       "Eggex_LineEnd", "Eggex_InputEnd"])
            assert(rendered.indexOf(key) >= 0, rendered);
        assertThrown!ParseError(parseEggex("/ ⊢ ⋆ /"));
        assertThrown!ParseError(parseEggex("/ ⋆ /"));
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var choice = / 'a' | 'b' /
            var pair = / 'a' 'b' /
            var repeated = / @choice ⋆ /
            assert ['abba'.search(repeated).group(0) === 'abba']
            assert ['éé'.search(/ 'é' ⋆ /).end(0) === 4]
            assert ['abab'.leftMatch(/ @pair ⋆ /).group(0) === 'abab']
            assert ['ababa'.leftMatch(/ 'ab' ⋆ /).group(0) === 'abab']
            var m = 'xabba42'.leftMatch(/ @choice ⋆ <capture d+ as n: int> /, pos=1)
            assert [m.start(1) === 5]
            assert [m.group('n') === 42]
            assert [m.group(1) === 42]
            assert [str(/ 'x' ⋆ /) === 'x*']
        `, mem);
        assertThrown!YshTypeError(mem.get("repeated").regexValue.asEre());
    }

    version (CRuntime_Glibc) unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var text = b'aa\nb'
            var line = / ⊢ 'a' ⋆ ⊣ /
            var whole = / ⟪ 'a' ⋆ ⟫ /
            assert [text ~ line]
            assert [text !~ whole]
            assert ['' ~ whole]
            assert ['aaa' ~ whole]
            assert [b'aa\n' !~ / 'a' ⟫ ; reg_newline /]
            assert [b'aa\n' ~ / 'a' ⊣ /]
            assert [b'aa\nb' !~ / ⟪ 'b' ; reg_newline /]
            assert [b'aa\nb' ~ / ⊢ 'b' ⟫ /]
            assert [text.leftMatch(/ ⊢ 'b' /) is null]
            assert [text.leftMatch(/ ⊢ 'b' /, pos=3).start(0) === 3]
            assert [text.leftMatch(/ ⟪ 'b' /, pos=3) is null]
            assert [text.search(/ ⊢ 'a' /, pos=1) is null]
            assert [text.search(/ ⊢ 'b' /, pos=1).end(0) === 4]
            assert [text.search(/ ⟫ /, pos=4).start(0) === 4]
            assert [text.endsWith(/ 'a' ⊣ /) === false]
            assert [b'a\nx'.endsWith(/ 'a' ; reg_newline /) === false]
            assert [b'a\na'.endsWith(/ 'a' ; reg_newline /) === true]
            assert [b'aa\na'.trimEnd(/ 'a' ⊣ /) === b'aa\n']
            assert [text.trimStart(/ ⊢ 'b' /) === text]
            assert ['⊢⋆⊣' ~ / ⟪ '⊢⋆⊣' ⟫ /]
        `, mem);
        assertThrown!YshTypeError(parseEggex("/ ⟫ /").bind(mem).asEre());
    }

    version (CRuntime_Glibc) unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var choice = / 'a' | 'b' /
            var p = / ⊢ @choice . <capture d+ as n: int> ⊣ /
            var m = b'x\nb\n43'.search(p, pos=2)
            assert [m.group(0) === b'b\n43']
            assert [m.group(1) === 43]
            assert [m.group('n') === 43]
            assert [m.start(1) === 4]
            assert [m.end('n') === 6]
            assert ['a' !~ p]
            assert ['xb.1' !~ p]
            assert [b'a\n2' !~ / ⊢ 'a' . d ⊣ ; reg_newline /]
            assert [b'a\n2' ~ / ⊢ 'a' !digit <capture d> ⊣ /]
            assert [_group(1) === '2']
            assert [b'a\n2' !~ / ⊢ 'a' !digit d ⊣ ; reg_newline /]
            var negated = / ⊢ 'a' ![space] d ⊣ /
            assert [b'a\n2' !~ negated]
            assert [b'a\n2' !~ / ^ '2' ⊣ /]
            assert [b'a\n2' ~ / ^ '2' ⊣ ; reg_newline /]
            var endOfLine = / ⊣ /
            assert [b'a\n2' ~ / 'a' @endOfLine /]
        `, mem);
    }
}
