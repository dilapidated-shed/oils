// Node 20+. Compare exact bytes, including output that is invalid UTF-8.
// node write-options.mjs PREVIOUS_D CANDIDATE_D
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';

const bins = process.argv.slice(2).map(path => resolve(path));
assert.equal(bins.length, 2, 'pass previous and candidate D executables');
const [previous, candidate] = bins;
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const env = {PATH: '/usr/bin:/bin', LC_ALL: 'C.UTF-8', TZ: 'UTC'};
function run(bin, source, status = 0) {
  const r = spawnSync(bin, ['--norc', '-c', source], {env, timeout: 15000, input: ''});
  if (r.error) throw r.error;
  assert.equal(r.status, status, r.signal || r.stderr.toString());
  if (status === 0) assert.equal(r.stderr.length, 0, r.stderr.toString());
  return r.stdout;
}

console.log('comparison\tcases\tprevious_sha256\tcandidate_sha256');
const ids = bins.map(bin => sha(readFileSync(bin)));
function passed(name, count) {
  console.log([name, count, ...ids].join('\t'));
}

// A flag-shaped word may be an operand, or the value of an earlier flag.
const flags = ['', '--sep _', '--end !', '--json', '--j8', '-n', '--sep --',
  "--end ''", '--', 'a', '-', '-n --json'];
const original = [];
for (const a of flags) for (const b of flags) {
  for (const tail of ['x y', '-- x -n', '-', '--json', "'x y' 'μ'"]) {
    original.push(`write ${a} ${b} ${tail}; write -- __end${original.length}`);
  }
}
const code = original.join('\n');
assert.deepEqual(run(candidate, code), run(previous, code));
passed('legacy-bytes', original.length);
const errors = ['--sep', '--end', '--wrong', '-x', '---', '--json --sep',
  '--sep a --wrong', '--j8 --end', '--end -n -e'];
for (const flag of errors) for (const bin of bins)
  assert.equal(run(bin, 'write ' + flag, 2).length, 0);
passed('legacy-failures', errors.length);

const legacy = [], typed = [];
const data = String.raw`-- -n 'a b' b'\yff' '--json'`;
const bools = [true, false];
for (const sep of [',', '-', 'μ', '']) for (const end of ['', '!', ' -- ']) {
  for (const json of bools) for (const j8 of bools) for (const n of bools) {
    const words = [json && '--json', j8 && '--j8', n && '-n'].filter(Boolean).join(' ');
    legacy.push(`write --sep '${sep}' --end '${end}' ${words} ${data}`);
    typed.push(`write ${data} (sep ↦ '${sep}', end ↦ '${end}', json ↦ ${json}, j8 ↦ ${j8}, n ↦ ${n})`);
  }
}
const expected = run(previous, legacy.join('\n'));
for (const binder of ['↦', '=']) {
  assert.deepEqual(run(candidate, typed.join('\n').replaceAll('↦', binder)), expected);
  passed('typed-' + binder, typed.length);
}
