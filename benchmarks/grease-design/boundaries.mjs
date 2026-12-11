// Compute expected byte offsets directly from short ASCII strings.
// Each Grease process receives the same ordered subjects as separate arguments.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdirSync, readFileSync, writeFileSync} from 'node:fs';
import {join, resolve} from 'node:path';

const [directory, binary, ...extra] = process.argv.slice(2);
if (!directory || !binary || extra.length) {
  throw Error('usage: node boundaries.mjs NEW_DIRECTORY GREASE_D_EXECUTABLE');
}
const shell = resolve(binary);
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const identity = digest(readFileSync(shell));
mkdirSync(directory);

function subjects(alphabet) {
  const words = [''];
  for (let size = 1; size <= 4; size++) {
    for (const prefix of words.filter(word => word.length === size - 1)) {
      for (const letter of alphabet) words.push(prefix + letter);
    }
  }
  assert.equal(words.length, 121);
  return words;
}

function run(source, inputs, count) {
  const result = spawnSync(shell, ['-c', source, 'probe', ...inputs], {
    cwd: directory, env: {LC_ALL: 'C.UTF-8', TZ: 'UTC', PATH: '/bin:/usr/bin'},
    encoding: 'utf8', timeout: 10000
  });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, source + result.stderr);
  assert.equal(result.stderr, '');
  const output = result.stdout.split('\n');
  assert.equal(output.pop(), '', 'incomplete line');
  assert.equal(output.length, count);
  for (const line of output) assert(!/[\t\r]/.test(line), 'invalid output field');
  return output;
}

function save(file, rows) {
  const bytes = rows.join('\n') + '\n';
  writeFileSync(join(directory, file), bytes);
  console.log(file, rows.length - 1, digest(bytes));
}

const lineStart = (s, i) => i === 0 || s[i-1] === '\n';
const lineEnd = (s, i) => i === s.length || s[i] === '\n';
const inputStart = (s, i) => i === 0;
const inputEnd = (s, i) => i === s.length;
const boundary = rule => (s, i) => rule(s, i) ? i : null;

function repeatedLetter(start, end) {
  return (s, i) => {
    if (!start(s, i)) return null;
    while (s[i] === 'a') i++;
    return end(s, i) ? i : null;
  };
}

const patterns = [
  ['⊢', boundary(lineStart)], ['⊣', boundary(lineEnd)],
  ['⟪', boundary(inputStart)], ['⟫', boundary(inputEnd)],
  ["⊢ 'a' ⋆ ⊣", repeatedLetter(lineStart, lineEnd)],
  ["⊢ 'a' ⋆ ⟫", repeatedLetter(lineStart, inputEnd)],
  ["⟪ 'a' ⋆ ⊣", repeatedLetter(inputStart, lineEnd)],
  ["⟪ 'a' ⋆ ⟫", repeatedLetter(inputStart, inputEnd)]
];

function expectedSpan(rule, mode, text, pos) {
  const limit = mode === 'leftMatch' ? pos : text.length;
  for (let i = pos; i <= limit; i++) {
    const end = rule(text, i);
    if (end !== null) return i + ' ' + end;
  }
  return 'absent';
}

const lines = subjects('ab\n');
const offsets = [];
for (const text of lines) {
  for (let pos = 0; pos <= text.length; pos++) offsets.push({text, pos});
}
const spans = ['mode\tflag\tpattern\tsubject_hex\tpos\texpected\tactual'];
const summaries = ['mode\tflag\tpattern\ttested\tmatched\tmissing\tfalse_hits\twrong_offsets'];
let spanErrors = 0;
for (const [pattern, rule] of patterns) {
  for (const mode of ['search', 'leftMatch']) {
    for (const flag of ['', 'reg_newline']) {
      const source = `
var p = / ${pattern} ${flag ? '; ' + flag : ''} /
for text in (ARGV) {
  for pos in (0 ..= len(text)) {
    var m = text.${mode}(p, pos=pos)
    if (m is null) { write -- absent } else { write -- "$[m.start(0)] $[m.end(0)]" }
  }
}`;
      const output = run(source, lines, offsets.length);
      let matched = 0, missing = 0, falseHits = 0, misplaced = 0;
      const key = [mode, flag || '-', pattern];
      for (const [row, {text, pos}] of offsets.entries()) {
        const expected = expectedSpan(rule, mode, text, pos);
        const actual = output[row];
        if (actual === expected) matched++;
        else if (actual === 'absent') missing++;
        else if (expected === 'absent') falseHits++;
        else misplaced++;
        spans.push([...key, Buffer.from(text).toString('hex'), pos, expected, actual].join('\t'));
      }
      summaries.push([...key, offsets.length, matched, missing, falseHits, misplaced].join('\t'));
      spanErrors += missing + falseHits + misplaced;
    }
  }
}

function pairEnd(text) {
  let end = 0;
  while (text.startsWith('ab', end)) end += 2;
  return end;
}

function choiceEnd(text) {
  const stop = text.indexOf('x');
  return stop === -1 ? text.length : stop;
}

function letterEnd(text) {
  let end = 0;
  while (text[end] === 'a') end++;
  return end;
}

const atoms = subjects('abx');
const repetitions = ['pattern\tinput\texpected\tactual'];
let repeatErrors = 0;
for (const [pattern, group, predict] of [
  ['/ @choice ⋆ /', '0', choiceEnd],
  ['/ @pair ⋆ /', '0', pairEnd],
  ["/ 'ab' ⋆ /", '0', pairEnd],
  ['/ @onePlus ⋆ /', '0', letterEnd],
  ["/ @choice ⋆ <capture 'x' as tail> /", "'tail'", s => s.includes('x') ? s.indexOf('x') + 1 : -1]
]) {
  const source = `
var choice = / 'a' | 'b' /
var pair = / 'a' 'b' /
var onePlus = / 'a'+ /
var p = ${pattern}
for text in (ARGV) {
  var m = text.leftMatch(p)
  if (m is null) { write -- -1 } else { write -- $[m.end(${group})] }
}`;
  const output = run(source, atoms, atoms.length);
  for (const [row, text] of atoms.entries()) {
    const expected = String(predict(text));
    if (expected !== output[row]) repeatErrors++;
    repetitions.push([pattern, text, expected, output[row]].join('\t'));
  }
}

assert.equal(digest(readFileSync(shell)), identity, 'executable changed during the run');
console.log('executable', identity);
save('boundaries.tsv', spans);
save('boundary-summary.tsv', summaries);
save('atom-repetition.tsv', repetitions);
console.log('differing spans', spanErrors, 'differing repetitions', repeatErrors);
assert.equal(spanErrors + repeatErrors, 0);
