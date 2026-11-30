module yshd.data_test;

version (unittest) {
    import std.stdio : File;
    import yshd.io_ysh : encodeDataValue, encodeJ8String, encodeBString,
        WriteEncoding, DataEncodeError;
    import yshd.pretty : prettyValue, prettyCell;
    import yshd.value : Value, YshDict, YshError;
    import yshd.program : executeProgram, parseProgram;
    import yshd.state : Memory;

    unittest {
        import yshd.value : repr;
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram("var name = 'expanded'\n" ~
            "cat <<'LITERAL'\n$should_not_expand \" } ( ;\nLITERAL\n" ~
            "cat <<EXPAND | cat\n$name \\\" \\$name\nEXPAND\n" ~
            "json read (&value) <<-'JSON'\n\t{\"k\": [1,2]}\n\tJSON\n" ~
            "func f() {\n cat <<END\n} unterminated ' \"\nEND\n}\ncall f()\n", mem);
        assert(repr(mem.get("value")) == `{"k": [1, 2]}`);
        output.rewind();
        string actual;
        while (!output.eof()) actual ~= output.readln();
        assert(actual == "$should_not_expand \" } ( ;\nexpanded \\\" $name\n} unterminated ' \"\n", actual);
        parseProgram("json read <<EOF\n${unset:?never execute}\nEOF\n");
        bool rejected;
        try { parseProgram("cat <<EOF\nno terminator\n"); } catch (YshError error) { rejected = error.status == 2; }
        assert(rejected);
        executeProgram("json read <<< '[0]'\n", mem);
        assert(repr(mem.get("_reply")) == "[0]");
    }

    unittest {
        import yshd.value : repr;
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            var x = 'global'
            func fill(place) {
              var x = 'local'
              call place->setValue('written')
              return (x)
            }
            var result = fill(&x)
            assert [x === 'written']
            assert [result === 'local']
            json read (&decoded) <<< '{"x":[42,true]}'
            assert [decoded.x === [42,true]]
            json read (&decoded) <<< '[broken]'
        `, mem);
        assert(mem.lastStatus == 1);
        assert(repr(mem.get("decoded")) == `{"x": [42, true]}`);
        executeProgram(`
            try { call fromJson('[+]') }
            assert [_error.code === 4]
            assert [_error.start_pos === 1]
            assert [_error.end_pos === 2]
            json8 read <<< "b'\\yff'"
            assert [_reply === b'\yff']
            json write (fromJson(toJson({a:[1,2]})), space=0)
            echo '{"p":3}' | json read (&piped)
            assert [piped.p === 3]
            echo updated | read --all (&x)
            assert [x === b'updated\n']
        `, mem);
        assert(mem.lastStatus == 0);
    }

    unittest {
        auto reusedValue = Value.list([Value.integer(1), Value.integer(2)]);
        auto dict = new YshDict();
        dict.set("left", reusedValue);
        dict.set("right", reusedValue);
        assert(encodeDataValue(Value.dictRef(dict)) == `{"left":[1,2],"right":[1,2]}`);
        assert(encodeDataValue(Value.list([Value.dict(), reusedValue]), WriteEncoding.json, 2) ==
            "[\n  {},\n  [\n    1,\n    2\n  ]\n]");
        reusedValue.listValue.items[0] = reusedValue;
        bool rejected;
        try { encodeDataValue(reusedValue); } catch (DataEncodeError error) { rejected = true; }
        assert(rejected);
        assert(encodeDataValue(reusedValue, WriteEncoding.j8, -1, false, true) == "[[...],2]");
        assert(prettyValue(reusedValue) == "(List)  [[...], 2]");
        assert(encodeDataValue(Value.range(1, 5), WriteEncoding.json, 2, false) == "null");
        assert(encodeDataValue(Value.floating(double.infinity)) == "null");
        assert(encodeDataValue(Value.floating(double.nan), WriteEncoding.j8) == "NAN");
        assert(encodeJ8String("μ\xff") == "b'μ\\yff'");
        assert(encodeBString("\x01\n") == "b'\\u{1}\\n'");
        assert(prettyValue(Value.str("a\\b")) == "(Str)   b'a\\\\b'");
        assert(prettyValue(Value.str("can't")) == "(Str)   b'can\\'t'");
        assert(prettyValue(Value.floating(-0.0)) == "(Float) -0.0");
        assert(prettyValue(Value.range(1, 100)) == "(Range 1 ..< 100)");
        auto cellDict = new YshDict();
        cellDict.set("age", Value.integer(42));
        import yshd.state : Cell;
        assert(prettyCell("x", new Cell(Value.dictRef(cellDict))) ==
            "x = (Cell exported:F readonly:F nameref:F val:(value.Dict d:{age (value.Int i:42)}))");
    }

    unittest {
        auto dict = new YshDict();
        dict.set("long key", Value.list([Value.integer(1), Value.integer(2)]));
        assert(prettyValue(Value.dictRef(dict)) == "(Dict)  {'long key': [1, 2]}");
        assert(prettyValue(Value.dictRef(dict), 18) ==
            "(Dict)\n{\n    'long key': [\n        1, 2\n    ]\n}");
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        executeProgram(`
            var x = {a: [1, 2]}
            json write (x, space=0)
            json8 write (x, space=4)
            pp value ('text')
            = null
            assert [toJson(x) === '{"a":[1,2]}']
            assert [toJson(INFINITY) === 'null']
            assert [toJson8(INFINITY) === 'INFINITY']
            var cycle = []
            call cycle->append(cycle)
            try { call toJson(cycle) }
            assert [_error.code === 4]
            json write (cycle)
        `, mem);
        assert(mem.lastStatus == 1);
        output.rewind();
        string actual;
        while (!output.eof()) actual ~= output.readln();
        assert(actual == "{\"a\":[1,2]}\n{\n    \"a\": [\n        1,\n        2\n    ]\n}\n" ~
            "(Str)   'text'\n(Null)  null\n", actual);
        parseProgram("json write (); pp value (); json write (undefined(), space=bad)");
    }
}
