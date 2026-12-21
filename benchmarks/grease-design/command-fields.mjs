// Node 20+, Linux, util-linux script. CANDIDATE_D [PREVIOUS_D]. No editor imports.
// Each probe supplies its own source fragments, byte offsets and expected output.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {existsSync, mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';

const bins = process.argv.slice(2).map(p => resolve(p));
assert.ok(bins.length === 1 || bins.length === 2, 'Pass CANDIDATE_D [PREVIOUS_D]');
const [trial, previous] = bins;
const hashes = () => bins.map(bin => createHash('sha256').update(readFileSync(bin)).digest('hex'));
const before = hashes();
const cwd = mkdtempSync(join(tmpdir(), 'grease-fields-'));
const env = {HOME:cwd, TZ:'UTC', LC_ALL:'C.UTF-8', PATH:'/usr/bin:/bin'};
const bytes = s => Buffer.byteLength(s);
const unescape = s => s.replace(/\\([\\tnr])/g, (_, c) => ({'\\':'\\', t:'\t', n:'\n', r:'\r'})[c]);

function run(bin, args, expectedStatus=0) {
  const r = spawnSync(bin, args, {cwd, env, input:'', timeout:5000, encoding:'utf8'});
  if (r.error || r.signal) throw r.error ?? Error(r.signal);
  assert.equal(r.status, expectedStatus, r.stderr || args.join(' '));
  assert(!existsSync(join(cwd, 'sentinel')), 'A query ran the source');
  return r.stdout;
}

function expectOutput(source, expected, control) {
  const execute = (bin, src) => run(bin, ['--norc', '-c', src]);
  assert.equal(execute(trial, source), expected, source);
  if (control !== undefined) {
    assert.equal(execute(trial, control), expected, control);
    if (previous) assert.equal(execute(previous, control), expected, control);
  }
}

function edit(source, point, ...actions) {
  const response = run(trial, ['--edit', source, String(point), ...actions]);
  assert(response.endsWith('\n'), response);
  const rows = response.slice(0, -1).split('\n');
  assert.equal(rows.length, actions.length, response);
  return rows.map(line => {
    const cells = line.split('\t').map(unescape);
    assert.equal(cells.length, 9, line);
    const [status, cursor, start, end, kind, owner, name, text, info] = cells;
    const raw = Buffer.from(text);
    for (const n of [cursor, start, end]) {
      assert.match(n, /^\d+$/);
      assert(+n <= raw.length && (raw[+n] & 0xc0) !== 0x80, line);
    }
    assert(+start <= +end, line);
    return {status, cursor:+cursor, start:+start, end:+end, kind, owner, name, text, info,
      selected:raw.subarray(+start, +end).toString()};
  });
}

function options(row, ...expected) {
  assert.deepEqual(row.info.split(' ').filter(Boolean).sort(), expected.sort(), row.text);
}

function unchanged(first, row) {
  for (const key of ['text', 'cursor', 'start', 'end', 'kind', 'owner', 'name'])
    assert.equal(row[key], first[key], key);
}

function check(label, probe) {
  try { probe(); }
  catch (error) { console.error('Failed probe', label); throw error; }
  console.log([label, 'ok', before[0], before[1] ?? '-'].join('\t'));
}

const funcs = 'func scale(x; factor=2, offset=0) { return (x × factor + offset) }\n' +
              'func add(x; amount=1) { return (x + amount) }\n';
const proc = 'proc greet (who; ; text=\'hey\', mark=\'!\') { write -- "$text $who$mark" }\n';
try {
  console.log('probe\tresult\tcandidate_sha256\tprevious_sha256');
  check('from-empty', () => {
    const rows = edit('', 0, 'replace:write', 'word:red', 'named:sep', "replace:', '",
      "word:'light blue'", 'word:extra argument', 'undo');
    assert.equal(rows[4].text, "write red 'light blue' (sep ↦ ', ')");
    assert.equal(rows[5].status, 'refused');
    unchanged(rows[4], rows[5]);
    unchanged(rows[3], rows[6]);
    expectOutput(rows[4].text, 'red, light blue\n');
  });
  check('terminal', () => {
    const input = ["write red blue", 'options', 'named:sep', 'ask', "replace:', '",
      'source', 'undo', 'undo', 'quit', ''].join('\n');
    const tty = spawnSync('/usr/bin/script', ['-qefc', 'exec "$GREASE" --edit', '/dev/null'],
      {cwd, env:{...env, SHELL:'/bin/sh', GREASE:trial}, input, encoding:'utf8', timeout:6000});
    assert.equal(tty.status, 0, tty.error || tty.stderr);
    const view = tty.stdout.replaceAll('\r\n','\n');
    assert(view.includes('sep end json j8 n'));
    assert(view.includes('write red blue (sep ↦ ⟨⟩)'));
    assert(view.includes('Str between words'));
    assert(view.includes("\nwrite red blue (sep ↦ ', ')\n"));
    assert(view.endsWith('word in write\nedit> \n'), view);
  });
  check('quoted-fields', () => {
    const left = "write\t", first = "'β, ; | (x) ↦'", right = '"one two"';
    const source = left + first + '  ' + right;
    const sequence = edit(source, 0, 'next', 'next', 'prev', 'replace:\'☼\'', 'undo');
    assert.deepEqual(sequence.slice(0,3).map(r => r.selected), [first, right, first]);
    assert.equal(sequence[1].start, bytes(left + first + '  '));
    assert.equal(sequence[3].text, left + "'☼'  " + right);
    assert.equal(sequence[4].text, source);
  });
  check('whole-pipeline', () => {
    const left = "write 'α';  ", pipeline = "write 'x; | y' | cat";
    const source = left + pipeline + '; write z';
    const [start, end] = edit(source, bytes(left + pipeline) - 1, 'start', 'end');
    assert.deepEqual([start.cursor, end.cursor], [bytes(left), bytes(left + pipeline)]);
    assert.equal(start.text, source);
    assert.equal(end.text, source);
  });
  check('cursor-boundaries', () => {
    const source = "write 'β↦'";
    // The two scalars begin at bytes 7 and 9, the closing quote at 12.
    for (const point of [7, 9, 12, 13]) {
      const [q] = edit(source, point, 'show');
      assert.equal(q.cursor, point);
      assert.equal(q.selected, "'β↦'");
    }
    for (const point of [8, 10, 11, 14, -1, '18446744073709551616'])
      assert.equal(run(trial, ['--edit', source, String(point), 'show'], 2), '');
  });
  check('write-discovery', () => {
    const source = 'write';
    const [a,b,c,d] = edit(source, 2, 'options', 'examples', 'ask', 'ask:What belongs here?');
    for (const r of [a,b,c,d]) {
      assert.equal(r.text, source);
      assert.equal(r.cursor, 2);
      assert(r.info.length);
    }
    options(a, 'sep', 'end', 'json', 'j8', 'n');
    assert.match(b.info, /\bwrite\b/);
    assert(run(trial, ['--norc', '-c', b.info]).length);
  });
  check('write-primary', () => {
    const source = "write -- '--sep' 'β γ' c";
    const [hole, filled, left, undo, original] =
      edit(source, 1, 'named:sep', "replace:','", 'options', 'undo', 'undo');
    assert.equal(hole.status, 'incomplete');
    assert.equal(hole.start, hole.end);
    assert(filled.text.startsWith(source));
    assert.match(filled.text, /sep\s*↦\s*','/);
    assert.equal(filled.status, 'ok');
    options(left, 'end', 'json', 'j8', 'n');
    expectOutput(filled.text, '--sep,β γ,c\n', "write --sep ',' -- '--sep' 'β γ' c");
    assert.equal(undo.text, hole.text);
    assert.equal(original.text, source);
  });
  check('write-old-spelling', () => {
    const source = "write --sep ':' -- 'a b' c";
    const [left, selected, changed] = edit(source, 0, 'options', 'named:sep', "replace:' # '");
    options(left, 'end', 'json', 'j8', 'n');
    assert.equal(selected.text, source);
    assert.equal(selected.selected, "':'");
    assert.equal(changed.text, "write --sep ' # ' -- 'a b' c");
    expectOutput(changed.text, 'a b # c\n');
  });
  for (const [name, value, older, output] of [
    ['sep', "':'", "--sep ':'", 'a:b\n'], ['end', "'!'", "--end '!'", 'a\nb!'],
    ['n', 'true', '-n', 'a\nb'], ['j8', 'true', '--j8', '"a"\n"b"\n'],
    ['json', 'true', '--json', '"a"\n"b"\n']
  ]) check('write/' + name, () => {
    const [hole, filled] = edit('write a b', 1, 'named:' + name, 'replace:' + value);
    assert.equal(hole.status, 'incomplete');
    assert.equal(filled.status, 'ok');
    expectOutput(filled.text, output, 'write ' + older + ' -- a b');
  });
  check('write-rejection', () => {
    for (const [arg, code] of [['unknown ↦ true', 2], ["n ↦ 'yes'", 3], ['sep ↦ 123', 3]])
      assert.equal(run(trial, ['--norc', '-c', 'write a b (' + arg + ')'], code), '');
  });
  check('proc-signature', () => {
    const source = proc + 'greet Ada';
    const [a, hole, filled, b] = edit(source, 'end', 'options', 'named:text', "replace:'hello'", 'options');
    options(a, 'text', 'mark');
    assert.equal(hole.status, 'incomplete');
    assert.match(filled.text, /text\s*↦\s*'hello'/);
    options(b, 'mark');
    expectOutput(filled.text, 'hello Ada!\n', source + " (; text='hello')");
  });
  check('nested-insertion', () => {
    const left = funcs + 'write -- $[add(', source = left + 'scale(5); amount=4)]';
    const [a, hole, filled, b] =
      edit(source, bytes(left) + 2, 'options', 'named:factor', 'replace:3', 'options');
    options(a, 'factor', 'offset');
    assert.equal(hole.status, 'incomplete');
    assert.match(filled.text, /factor\s*↦\s*3/);
    options(b, 'offset');
    expectOutput(filled.text, '19\n', left + 'scale(5; factor=3); amount=4)]');
  });
  check('nested-traversal', () => {
    const left = funcs + 'write -- $[add(scale(';
    const source = left + '5; factor ↦ 3); amount=4)]';
    const rows = edit(source, bytes(left), 'show', 'next', 'prev');
    assert.deepEqual(rows.map(r => r.selected), ['5', '3', '5']);
    assert.equal(rows[1].name, 'factor');
    assert.equal(rows[1].owner, 'scale');
  });
  check('value-flow', () => {
    const left = funcs + 'write -- $[5 ▷ ', source = left + 'scale(factor↦3)]';
    const [a, field, changed] = edit(source, bytes(left) + 2, 'options', 'named:factor', 'replace:7');
    options(a, 'offset');
    assert.equal(field.selected, '3');
    assert.equal(changed.text, left + 'scale(factor↦7)]');
    expectOutput(changed.text, '35\n', funcs + 'write -- $[scale(5; factor=7)]');
  });
  // The same structure can contain commas, inner delimiters and multibyte operators.
  for (const bind of ['=', ' ↦ ']) for (const [value, number] of [
    ['3', 3], ['(1 + 2)', 3], ['[8,4][1]', 4], ['3 × 4', 12], ['add(3; amount=2)', 5]
  ]) check('field/' + bind.trim() + '/' + value, () => {
    const left = funcs + 'write -- $[add(scale(5; factor' + bind;
    const right = ', offset=1); amount ↦ 4)]', source = left + value + right;
    const [selected, changed] = edit(source, bytes(left) - bytes('factor' + bind), 'named:factor', 'replace:7');
    assert.equal(selected.text, source);
    assert.equal(selected.start, bytes(left));
    assert.equal(selected.end, bytes(left + value));
    assert.equal(changed.text, left + '7' + right);
    expectOutput(source, String(5 * number + 5) + '\n',
      funcs + 'write -- $[add(scale(5; factor=' + value + ', offset=1); amount=4)]');
    expectOutput(changed.text, '40\n');
  });
  check('missing-value-and-closers', () => {
    const source = funcs + 'write -- $[add(scale(5; factor ↦ ';
    const [q, r, closed] = edit(source, 'end', 'show', 'replace:4', 'close');
    assert.equal(q.status, 'incomplete');
    assert.equal(q.text, source);
    assert.equal(r.text, source + '4');
    assert.equal(r.status, 'incomplete');
    assert.equal(closed.text, source + '4))]');
    assert.equal(closed.status, 'ok');
    expectOutput(closed.text, '21\n');
  });
  check('missing-option-value', () => {
    const source = 'write --sep';
    const [q, hole, changed] = edit(source, 'end', 'show', 'named:sep', "replace:','");
    assert.equal(q.status, 'incomplete');
    assert.equal(q.text, source);
    assert.equal(hole.start, hole.end);
    assert.match(changed.text, /^write --sep\s+','$/);
    assert.equal(changed.status, 'ok');
    expectOutput(changed.text + ' -- a b', 'a,b\n');
  });
  check('missing-quote', () => {
    const source = "write 'unfinished; (↦";
    const [q, closed] = edit(source, 'end', 'show', 'close');
    assert.equal(q.status, 'incomplete');
    assert.equal(q.text, source);
    assert.equal(closed.status, 'ok');
    assert.equal(closed.text, source + "'");
    expectOutput(closed.text, 'unfinished; (↦\n');
  });
  check('open-call', () => {
    const source = funcs + 'write -- $[add(scale(';
    const [q] = edit(source, 'end', 'options');
    assert.equal(q.status, 'incomplete');
    assert.equal(q.cursor, bytes(source));
    assert.equal(q.text, source);
    options(q, 'factor', 'offset');
  });
  check('pipeline-hole', () => {
    const source = "write 'a | b' | ";
    const [hole, repaired] = edit(source, 'end', 'show', 'replace:cat');
    assert.equal(hole.status, 'incomplete');
    assert.equal(hole.start, bytes(source));
    assert.equal(hole.end, bytes(source));
    assert.equal(repaired.text, source + 'cat');
    expectOutput(repaired.text, 'a | b\n');
  });
  check('interior-hole', () => {
    const source = "write a b (sep ↦ , end ↦ '!')";
    const [hole, blocked, filled] = edit(source, 1, 'named:sep', 'close', "replace:':'");
    assert.equal(hole.status, 'incomplete');
    assert.equal(blocked.status, 'refused');
    unchanged(hole, blocked);
    assert.equal(filled.text, "write a b (sep ↦ ':', end ↦ '!')");
    expectOutput(filled.text, 'a:b!');
  });
  check('unknown-owner', () => {
    const source = "unknowncmd 'x, y'";
    const [query, insert] = edit(source, 0, 'options', 'named:sep');
    assert.equal(query.info, 'unknown');
    assert.equal(insert.status, 'refused');
    assert.equal(insert.text, source);
  });
  check('undeclared', () => {
    const source = proc + 'greet Ada';
    const [result] = edit(source, 'end', 'named:who');
    assert.equal(result.status, 'refused');
    assert.equal(result.text, source);
  });
  check('duplicate-name', () => {
    const left = funcs + 'write -- $[', source = left + 'scale(5; factor=1, factor ↦ 4)]';
    const [result] = edit(source, bytes(left) + 1, 'named:factor');
    assert.equal(result.status, 'refused');
    assert.equal(result.text, source);
    expectOutput(source, '20\n');
  });
  check('uncertain-spread', () => {
    const [q, insert] = edit('write a b (; …opts)', 1, 'options', 'named:sep');
    assert.equal(q.info, 'unknown');
    assert.equal(insert.status, 'refused');
    unchanged(q, insert);
  });
  check('malformed-source', () => {
    const source = "write a b (sep ↦ ',' end ↦ 'x')";
    const [first, ...attempts] = edit(source, 1, 'show', 'named:sep', "replace:'+'", 'close');
    assert.equal(first.status, 'invalid');
    assert.equal(first.text, source);
    for (const row of attempts) {
      assert.equal(row.status, 'refused');
      unchanged(first, row);
    }
  });
  check('atomic-rejection', () => {
    const source = "write 'α' b";
    const [word, ...attempts] =
      edit(source, 7, 'show', 'replace:x y', 'replace:x; touch sentinel', 'replace:x | touch sentinel',
        'replace:x # hide', 'named:sep; touch sentinel');
    for (const row of attempts) {
      assert.equal(row.status, 'refused');
      unchanged(word, row);
    }
    const [hole, injected, escaped, restored] = edit(source, 1, 'named:sep',
      "replace:';', end ↦ 'x'", "replace:';'); touch sentinel; write a (sep ↦ 'x'", 'undo');
    for (const row of [injected, escaped]) {
      assert.equal(row.status, 'refused');
      unchanged(hole, row);
    }
    assert.equal(restored.text, source);
    assert.equal(restored.cursor, 1);
  });
  check('written-order', () => {
    const left = "var trace = []\nfunc t(x) { call trace->append(x); return (1) }\n" +
      "func f(x; a, b) { return (x + a + b) }\nwrite -- $[";
    const source = left + "f(a ↦ t('A'), t('x'), b=t('B'))] @trace";
    const [, changed] = edit(source, bytes(left), 'named:a', "replace:t('N')");
    assert.equal(changed.text, source.replace("'A'", "'N'"));
    expectOutput(changed.text, '3\nN\nx\nB\n', left + "f(a=t('N'), t('x'), b=t('B'))] @trace");
  });
  check('inspection', () => {
    for (const source of ['var x = f(a ↦ 1)', "write a b (sep ↦ ',')"]) {
      const tokens = run(trial, ['--norc', '--tool', 'tokens', '-c', source]);
      assert.match(tokens, /Expr_NamedBind\s+'\\xe2\\x86\\xa6'/);
      const tree = run(trial, ['--norc','-n','--ast-format','abbrev-text','-c', source]);
      assert.match(tree, /NamedArg/);
      assert.match(tree, /Expr_NamedBind "↦"/);
    }
  });
  check('operator-or-data', () => {
    for (const mark of ['\u200b', '\u200d', '\ufe0e', '\ufe0f']) {
      expectOutput("write -- '↦" + mark + "'", '↦' + mark + '\n');
      assert.equal(run(trial, ['--norc', '-n', '-c', "write a b (sep ↦" + mark + " ',')"], 2), '');
    }
    assert.equal(run(trial, ['--norc', '-n', '-c', 'var x ↦ 42'], 2), '');
  });
  check('non-execution', () => {
    run(trial, ['--norc', '-c', 'write -- $(touch positive)']);
    assert(existsSync(join(cwd, 'positive')));
    const source = 'write -- $(touch sentinel)';
    for (const row of edit(source, 1, 'show', 'options', 'ask', 'examples', 'end', 'start')) {
      assert.equal(row.text, source);
      assert.equal(row.status, 'ok');
    }
    const [added, query, restored] = edit('write x', 6, 'replace:$(touch sentinel)', 'options', 'undo');
    assert.equal(added.text, 'write $(touch sentinel)');
    unchanged(added, query);
    assert.equal(restored.text, 'write x');
  });
  check('sibling-after-hole', () => {
    const left = 'write a (sep ↦ ); ', text = left + '漢字 abc';
    const [start, end] = edit(text, 'end', 'start', 'end');
    assert.equal(start.cursor, bytes(left));
    assert.equal(start.selected, '漢字');
    assert.equal(end.cursor, bytes(text));
  });
  check('new-lines', () => {
    for (const before of ['', 'write α\n', 'write α; ', 'write α\n  ']) {
      const [empty, next] = edit(before, 'end', 'show', 'replace:write');
      assert.equal(empty.start, bytes(before));
      assert.equal(empty.end, empty.start);
      assert.equal(next.text, before + 'write');
      const [head] = edit(before + 'write b', bytes(before), 'start');
      assert.equal(head.cursor, bytes(before));
      assert.equal(head.selected, 'write');
    }
  });
  check('partial-name', () => {
    for (const [before, key, value, close, expected] of [
      ["write a b (se", 'sep', "':'", ')', 'a:b\n'],
      [funcs + 'write -- $[scale(7; fac', 'factor', '3', ')]', '21\n']
    ]) {
      const [q, , , done] = edit(before, 'end', 'options', 'named:' + key, 'replace:' + value, 'close');
      options(q, key);
      assert.equal(q.status, 'incomplete');
      assert(done.text.endsWith(key + ' ↦ ' + value + close));
      expectOutput(done.text, expected);
    }
  });
  check('unfinished-double-quote', () => {
    const src = 'write -- "μ $[toJson([1,2]; space ↦ ';
    const [hole, , done] = edit(src, 'end', 'show', 'replace:0', 'close');
    assert.equal(hole.start, bytes(src));
    assert.equal(hole.name, 'space');
    assert.equal(done.text, src + '0)]"');
    expectOutput(done.text, 'μ [1,2]\n');
  });
  check('empty-argument', () => {
    const src = 'write -- $[toJson(';
    const [slot, filled, done] = edit(src, 'end', 'show', 'replace:3', 'close');
    assert.equal(slot.selected, '');
    assert.equal(filled.text, src + '3');
    assert.equal(done.text, src + '3)]');
    expectOutput(done.text, '3\n');
  });
  check('redirect-and-comment', () => {
    const src = "write 'a # b' > sentinel # leave this alone";
    const [end, , , result] = edit(src, 0, 'end', 'options', 'named:sep', "replace:':'");
    assert.equal(end.cursor, bytes("write 'a # b' > sentinel"));
    assert.equal(end.selected, 'sentinel');
    assert.equal(result.text, "write 'a # b' (sep ↦ ':') > sentinel # leave this alone");
  });
  check('scope-and-expansion', () => {
    for (const src of ['var toJson = 42; call toJson(1)',
        funcs + 'setvar add = scale; call add(4)', 'write ✱.md', 'write @args']) {
      const [query, refused] = edit(src, 'end', 'options', 'named:sep');
      options(query, 'unknown');
      assert.equal(refused.status, 'refused');
      unchanged(query, refused);
    }
    options(edit("write '✱.md'", 'end', 'options')[0], 'sep', 'end', 'n', 'json', 'j8');
  });
  check('tested-examples', () => {
    for (const name of ['toJson', 'toJson8']) {
      const [q, e] = edit('call ' + name + '(1)', 'end', 'options', 'examples');
      options(q, 'space', 'type_errors');
      unchanged(q, e);
      assert.deepEqual(JSON.parse(run(trial, ['--norc', '-c', e.info])), [1, 2]);
    }
    const [q, , done] = edit("call setVar('x', 2)", 'end', 'options', 'named:global', 'replace:true');
    options(q, 'global');
    expectOutput(done.text + '; write -- $x', '2\n');
  });
  // Stability at every scalar prefix is distinct from successful recovery.
  // Unsupported prefixes may be invalid, but must stay intact.
  const prefixes = new Set();
  for (const command of [
    "write -- 'β, ;' ➔ (sep ↦ ',', end ↦ '!') | cat",
    'write -- "a $[toJson([1,2]; space ↦ 2)]"',
    'write a (sep ↦ ); 漢字 abc',
    "write -- $(write a b (sep ↦ ',')) > sentinel",
    funcs + 'write -- $[add(7 ▷ scale(; factor ↦ 3); amount=2)]',
    'write a\nwrite b; write --sep "ν" -- a b',
  ]) {
    let source = '';
    for (const scalar of command) { prefixes.add(source); source += scalar; }
    prefixes.add(source);
  }
  check('preserve-' + prefixes.size + '-prefixes', () => {
    for (const text of prefixes) {
      const [initial, ...rest] = edit(text, 'end', 'show', 'options', 'ask', 'examples',
        'start', 'end', 'prev', 'next');
      for (const row of [initial, ...rest]) assert.equal(row.text, text);
      for (const row of rest.slice(0, 3)) unchanged(initial, row);
    }
  });
  assert.deepEqual(hashes(), before);
} finally {
  rmSync(cwd, {recursive:true, force:true});
}
