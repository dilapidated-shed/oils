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
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            declare -A assoc=([name]=one ['a+1']=two [0]=three)
            key='1],a[1'
            assoc["$key"]=four
            echo "${assoc[$key]}" "${assoc['a+1']}" "${assoc[0]}"
            unset -v 'assoc["$key"]' 'assoc["name"]'
            echo "${#assoc[@]}"
            i=0
            a=(first second)
            unset 'a[i++]'
            echo "$i" "${a[@]}"
            unset %
            echo "$?"
        `, mem);
        assert(contents(mem.outputFile) == "four two three\n2\n1 second\n2\n");
        foreach (source; ["echo ${assoc[a+1]}", "echo ${assoc[name]:-fallback}",
                "assoc[name]=invalid", "unset 'assoc[name]'"])
            assertThrown!FatalRuntimeError(executeProgram(source, mem), source);
        assert(mem.get("assoc").shellContainer.length == 2);
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram("declare -A assoc=([K]=kept)", mem);
        // Dynamic destinations share the command-substitution guard.
        foreach (source; ["unset -v 'assoc[$(echo K)]'", "printf -v 'assoc[$(echo K)]' %s changed"]) {
            assertThrown!FatalRuntimeError(executeProgram(source, mem), source);
            assert(mem.options.get("_allow_command_sub"));
            assert(mem.get("assoc").shellContainer.get("K").stringValue == "kept");
        }
        executeProgram("shopt -s eval_unsafe_arith; unset -v 'assoc[$(echo K)]'", mem);
        assert(mem.lastStatus == 0 && !mem.get("assoc").shellContainer.length);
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

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            i=1
            a=([100+i++]=$((i++)) [200+i++]=$((i++)))
            echo "${!a[@]}" "${a[@]}" "$i"
            a=([0]=1+2+3 [a[0]]=10 [a[6]]=hello [10]+=!)
            echo "${a[@]}"
            a+=([6]=new [a[0]]+=":${a[6]}")
            echo "${a[6]}"
            declare -A m=(first 1 last)
            m+=([first]+=2 ['two words']=ok)
            echo "${m['first']}:${m['last']}:${m['two words']}"
        `, mem);
        assert(contents(mem.outputFile) == "103 204 1 2 5\n1+2+3 10 hello!\nnew:10\n12::ok\n");
        assertThrown!FatalRuntimeError(executeProgram("declare -a m=(value)", mem));
        assertThrown!FatalRuntimeError(executeProgram("m=([x]=ok missing)", mem));
    }

    unittest {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        executeProgram(`
            first=one b[4]="$first" b[5]= last="${b[4]}!"
            echo "${b[4]}:${b[5]}:$last"
            command typeset -a other=(a 'b c')
            builtin declare -p other
            readonly value=old
            typeset +r value=new
            value=final
            ble/foo() { echo "$value"; }
            ble/foo
            set -- one two
            echo oops > "$@"
            echo status=$?
        `, mem);
        assert(contents(mem.outputFile) == "one::one!\ndeclare -a other=(a 'b c')\nfinal\nstatus=1\n");
        assertThrown!ParseError(parseProgram("a=1 b[0+]=x"));
        assertThrown!ParseError(parseProgram("a=1 b[1]=x echo no"));
        assertThrown!ParseError(parseProgram("a=1 for i in x; do echo bad; done"));
        executeProgram("readonly fixed=old", mem);
        foreach (rhs; ["=(x)", "+=(x)", "+=x"]) {
            assertThrown!FatalRuntimeError(executeProgram("declare +r fixed" ~ rhs, mem));
            assert(mem.get("fixed").stringValue == "old" && mem.getCell("fixed").readOnly);
        }
    }
}
