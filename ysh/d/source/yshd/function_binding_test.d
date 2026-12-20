module yshd.function_binding_test;

version (unittest) {
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;

    private void check(string source) {
        auto mem = new Memory(File.tmpfile(), File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(source, mem);
        assert(mem.lastStatus == 0);
    }

    // Required parameters can follow defaults in both typed groups.
    unittest {
        check(`
            var calls = 0
            func next() { setglobal calls += 1; return (calls) }
            func mixed(first=next(), second, third=null; x=next(), y) {
                return ([first, second, third, x, y])
            }
            assert [2 === calls]
            assert [ [7, 8, null, 2, 9] === mixed(7, 8; y=9)]
            assert [ [0, 1, 2, 3, 4] === mixed(0, 1, 2; x=3, y=4)]
            try { call mixed(7; y=9) }
            assert [3 === _error.code]
            try { call mixed(7, 8) }
            assert [3 === _error.code]
            assert [2 === calls]
        `);
    }

    // A stored => captures the receiver and lexical function before rebinding.
    unittest {
        check(`
            func add(x, y; scale=1) { return (scale * (x + y)) }
            var saved = 3 => add
            assert [16 === saved(5; scale=2)]
            func add(x, y) { return (x - y) }
            assert [8 === saved(5)]
            assert [-2 === (3 => add(5))]
            func prop(x) { return (x.prop) }
            var obj = Object(null, {prop: 45})
            assert [45 === (obj => prop())]
            assert ['Obj' === (obj => type())]
            func len(items) { return (42) }
            func upper(s) { return ('wrong') }
            assert [42 === ([1] => len())]
            assert ['OK' === ('ok' => upper())]
        `);
    }

    // A failed method lookup must stop any argument side effects.
    unittest {
        check(`
            var items = []
            var push = items->append
            call push(1)
            var seen = 0
            func sideEffect() { setglobal seen += 1; return (2) }
            try { call items.append(sideEffect()) }
            assert [3 === _error.code]
            try { call items->indexOf(sideEffect()) }
            assert [3 === _error.code]
            try { call items->len() }
            assert [3 === _error.code]
            assert [0 === seen]
            func append(xs, x) { return (xs ++ [x]) }
            assert [ [1, 3] === (items => append(3))]
            assert [ [1] === items]
            var d = {}
            try { call d.keys() }
            assert [3 === _error.code]
            setvar d.keys = 'literal'
            assert ['literal' === d.keys]
            assert [ ['keys'] === (d => keys())]
        `);
    }

    // Mutations access the object's own properties. Augmented assignments
    // resolve the target before the RHS and read the current value after it.
    unittest {
        check(`
            func lookup(self, key) { return (99) }
            var proto = Object(null, {__index__: lookup, inherited: 7})
            var o = Object(proto, {answer: 40})
            setvar o['answer'] += 2
            assert [42 === o.answer]
            assert [99 === o['answer']]
            try { setvar o.inherited += 2 }
            assert [3 === _error.code]
            assert [7 === o.inherited]
            setvar o['inherited'] = 9
            assert [9 === o.inherited and 7 === proto.inherited]
            setvar o['new'], o.answer = o.answer, 0
            assert [42 === o.new and 0 === o.answer]
            try { setvar o[1] = 2 }
            assert [3 === _error.code]
        `);
    }

    unittest {
        check(`
            var o = Object(null, {answer: 40})
            try { setvar o['answer'] = 99 }
            assert [3 === _error.code]
            assert [40 === o.answer]
            func getter(self, k) { return (self.answer) }
            setvar o = Object(Object(null, {__index__: getter}), {answer: 40})
            var calls = 0
            func key() { setglobal calls += 1; return ('answer') }
            func change() { setglobal o.answer = 90; return (2) }
            setvar o[key()] += change()
            assert [92 === o.answer]
            assert [1 === calls]
            func increment() { setglobal o['answer'] += 1 }
            call increment()
            assert [93 === o.answer]
        `);
    }

    unittest {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", true);
        executeProgram(`
            func row(self, k) { echo called; return (self.values) }
            var parent = Object(null, {__index__: row})
            var o = Object(parent, {values: [40]})
            setvar o['a'][0] += 2
            assert [42 === o.values[0]]
        `, mem);
        output.rewind();
        assert(output.readln() == "called\n");
        assert(!output.readln().length);
    }

    // Typed method arguments and Str subscripts don't coerce integer strings.
    unittest {
        check(`
            var items = [4, 5]
            try { call list(b'\yff') }
            assert [3 === _error.code]
            try { call list('abc') }
            assert [3 === _error.code]
            try { call items->insert('1', 6) }
            assert [3 === _error.code]
            assert [ [4, 5] === items]
            try { call 'abc'.find('b', start='1') }
            assert [3 === _error.code]
            try { call 'abc'.findLast('b', end='2') }
            assert [3 === _error.code]
            try { call 'abc'['1'] }
            assert [3 === _error.code]
            assert [5 === items['1']]
            assert ['bc' === 'abc'['1':]]
            assert ['b' === 'abc'[1]]
        `);
    }
}
