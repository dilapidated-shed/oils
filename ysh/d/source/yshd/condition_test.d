module yshd.condition_test;

version (unittest) {
    import std.exception : assertThrown;
    import std.stdio : File;
    import std.string : indexOf;
    import yshd.expr : ParseError;
    import yshd.options : ShellOptions;
    import yshd.program : executeProgram, parseProgram, syntaxTreeText;
    import yshd.state : Memory;
    import yshd.value : YshError;

    unittest {
        const definition = `same() { [ "$1" = "$2" ]; }`;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        mem.options.set("errexit", false);
        auto tree = syntaxTreeText(`[ "$left" = "$right" ]`, mem.options);
        assert(tree.indexOf("Lit_LBracket") >= 0 && tree.indexOf("Lit_RBracket") >= 0, tree);
        assert(tree.indexOf("ArgList") < 0, tree);
        executeProgram(definition, mem);
        assert(mem.lastStatus == 0);
        executeProgram("same x x", mem);
        assert(mem.lastStatus == 2);
        mem.errorFile.rewind();
        assert(mem.errorFile.readln().indexOf("simple_test_builtin") >= 0);
        executeProgram("assert [1 + 1 === 2]", mem);
        assert(mem.lastStatus == 0);
        assertThrown!ParseError(parseProgram("assert [1 + ]", mem.returnMode, mem.options));
        assertThrown!ParseError(parseProgram("[[ x = x ]]", mem.returnMode, mem.options));

        auto osh = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(definition ~ "; same x x", osh);
        assert(osh.lastStatus == 0);
        executeProgram("same x y", osh);
        assert(osh.lastStatus == 1);
        executeProgram("[[ x = x ]]", osh);
        assert(osh.lastStatus == 0);
    }

    unittest {
        auto options = new ShellOptions();
        auto chain = syntaxTreeText("⟦ a -a b ∧ ¬ c ⟧", options);
        assert(chain == q"EOS
(command.DBracket
  left:<KW_DLeftBracket "⟦">
  expr:(bool_expr.LogicalAnd
    left:(bool_expr.WordTest w:(w <Lit_Chars a>))
    right:(bool_expr.LogicalAnd
      left:(bool_expr.WordTest w:(w <Lit_Chars b>))
      right:(bool_expr.LogicalNot
        child:(bool_expr.WordTest w:(w <Lit_Chars c>))
      )
    )
  )
  right:<Lit_DRightBracket "⟧">
)
EOS"[0 .. $ - 1]);
        auto overloaded = syntaxTreeText("[[ -n == -n ⟧", options);
        assert(overloaded.indexOf("op_id:BoolBinary_GlobDEqual") >= 0);
        assert(overloaded.indexOf("left:(w <BoolUnary_n -n>)") >= 0);
        assert(overloaded.indexOf("right:(w <BoolUnary_n -n>)") >= 0);
        auto delimiter = syntaxTreeText("⟦ -n ]] ⟧", options);
        assert(delimiter.indexOf(`child:(w <Lit_DRightBracket "]]">)`) >= 0);
        auto regex = syntaxTreeText("[[ x =~ ^(a b|c)[0-9]+$ ]]", options);
        assert(regex.indexOf("op_id:BoolBinary_EqualTilde") >= 0);
        assert(regex.indexOf("word_part.BashRegexGroup") >= 0);
        assert(regex.indexOf("<Lit_Chars a>\n          <Lit_Chars \" \">\n          <Lit_Chars b>") >= 0);
        assertThrown!ParseError(syntaxTreeText("[[ ! ! a ]]", options));
        assertThrown!ParseError(syntaxTreeText("⟦ -n x ⟧", new ShellOptions(true)));
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        foreach (source; ["[[ -n == (a b) ]]", "⟦ -a < (a b) ⟧", "[[ (-n) ]]"]) {
            assertThrown!ParseError(executeProgram(source, mem), source);
        }
        executeProgram("[[ ( x =~ (a b|x) ) && -n x ]]", mem);
        assert(mem.lastStatus == 0);
        executeProgram("[[ ')' =~ ) ]]", mem);
        assert(mem.lastStatus == 0);
        auto standalone = syntaxTreeText("[[ ')' =~ ) ]]", mem.options);
        assert(standalone.indexOf(`right:<Op_RParen ")">`) >= 0);
    }

    unittest {
        auto output = File.tmpfile();
        auto errors = File.tmpfile();
        auto mem = new Memory(output, errors);
        executeProgram("value=expanded\ncat <<FIRST; ⟦ a <=z ⟧; cat <<'SECOND'\n"
            ~ "$value\nFIRST\n$value\nSECOND\n"
            ~ "printf '%s\\n' \"$(cat <<'END'; [[ x == x ]]\n"
            ~ "captured ) \"\nEND\n)\"\n", mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "expanded\n");
        assert(output.readln() == "$value\n");
        assert(output.readln() == "captured ) \"\n");
        assert(output.readln().length == 0);
        errors.rewind();
        assert(errors.readln().length == 0);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("parse_brace", true);
        executeProgram(`
            var text = 'abc123'
            [[ $text =~ ([[:alpha:]]+)([[:digit:]]+) ]]
            assert [_group(1) === 'abc']
            assert [_group(2) === '123']
            var previous = _group(0)
            [[ yes || $undefined ]]
            [[ '' && $undefined ]]
            [[ ! -n '' && ( 'name.cc' == *.cc || '' ) ]]
            [[ 'name.cc' != '*.cc' ]]
            assert [_group(0) === previous]
            [[ '(' =~ '(' ]]
            [[ -c /dev/null ]]
        `, mem);
        assert(mem.lastStatus == 0);
        bool invalidRegex;
        try { executeProgram("[[ x =~ + ]] || true", mem); }
        catch (YshError error) { invalidRegex = error.status == 2; }
        assert(invalidRegex);
        executeProgram(`
            [[ 3 -gt 2 ]] && echo greater
            [[ x == y ]] || echo unequal
            if [[ $text =~ [[:digit:]]+ ]] { echo matched }
            [[ -d / ]]
            [[ -z '' ]]
        `, mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "greater\n");
        assert(output.readln() == "unequal\n");
        assert(output.readln() == "matched\n");
        parseProgram("[[ yes || $[missing()] ]]");
        bool rejected;
        try { parseProgram("[[ yes || ]]"); } catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);
    }

    unittest {
        auto errors = File.tmpfile();
        auto mem = new Memory(File.tmpfile(), errors);
        foreach (source; [
                "[[ -c /dev/null && /dev/null -ef /dev/null ]]",
                "[[ -O . && -G . ]]",
                "[[ /dev/null -nt '' && '' -ot /dev/null ]]",
                "[[ ! -o does_not_exist ]]",
                "shopt -s nocasematch; [[ x =~ X ]]",
                "v=(one); [[ -v 'v[0]' && ! -v 'v[1]' ]]",
                "[[ b>a\n&& a<b\n&& b>=a\n]]",
                "⟦ ¬ '' ∧ x == x ⟧",
                "⟦ -n ]] ⟧",
                "[[ -n ⟧ ]]",
                "[[ ¬ '' ]]"]) {
            executeProgram(source, mem);
            assert(mem.lastStatus == 0, source);
        }
        foreach (source; ["[[ -t word ]]", "[[ -R name ]]", "[[ -N /dev/null ]]"]) {
            bool rejected;
            try { executeProgram(source, mem); }
            catch (YshError error) { rejected = error.status == 1; }
            assert(rejected, source);
        }
        foreach (source; ["[[ ]]", "[[ -c ]]", "[[ -f < ]]", "[[ && ]]", "[[ a\n== a ]]",
                "⟦ x ⟧>out"]) {
            bool rejected;
            try { parseProgram(source); }
            catch (YshError error) { rejected = error.status == 2; }
            assert(rejected, source);
        }
        errors.rewind();
        assert(errors.readln().length == 0);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("parse_brace", true);
        executeProgram(`
            if false; then echo bad
            elif true; then echo legacy
            else echo bad
            fi
            if true
            then
              if false; then echo bad; else echo nested; fi
            fi
            if true; then echo piped; fi | cat
            if true { echo braces }
            if false; then echo bad; fi
        `, mem);
        assert(mem.lastStatus == 0);
        output.rewind();
        assert(output.readln() == "legacy\n");
        assert(output.readln() == "nested\n");
        assert(output.readln() == "piped\n");
        assert(output.readln() == "braces\n");
        output.seek(0, 2);
        auto documentStart = output.tell();
        executeProgram("if true; then cat <<EOF\nfi is data\nEOF\nfi\n", mem);
        output.seek(documentStart);
        assert(output.readln() == "fi is data\n");
        // Empty command lists are legal. A stray semicolon is not a list.
        parseProgram("if true; then fi");
        parseProgram("if true; then :; else fi");
        foreach (source; ["if false; then var bad = (1 +); fi", "if true; then ; fi", "if true; then :; else ; fi", "if ; then :; fi"])
        {
            bool rejected;
            try { parseProgram(source); } catch (YshError error) { rejected = error.status == 2; }
            assert(rejected, source);
        }
    }

    unittest {
        string nested;
        foreach (i; 0 .. 20) nested ~= "if (true) {\n";
        nested ~= "echo deepest\n";
        foreach (i; 0 .. 20) nested ~= "}\n";
        parseProgram(nested);
    }
}
