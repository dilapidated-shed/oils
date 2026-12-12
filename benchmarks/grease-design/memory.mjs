// Node 18+, Linux with /proc. Run on a quiet host with real Grease executables.
// node memory.mjs ORIGINAL CANDIDATE [EVEN_ROUNDS=4] > memory.tsv
// Report the whole live process, including allocator and GC effects. VmRSS is
// sampled after all eval calls and before letting the shell finish its read.
import assert from 'node:assert/strict';
import {observe} from './read-barrier.mjs';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';

const [original, candidate, repetitions = '4', ...extra] = process.argv.slice(2);
const rounds = Number(repetitions);
if (process.platform !== 'linux' || !original || !candidate || extra.length ||
    !Number.isSafeInteger(rounds) || rounds < 2 || rounds % 2) {
  throw Error('Linux usage: node memory.mjs ORIGINAL CANDIDATE [EVEN_ROUNDS=4] > memory.tsv');
}
const digest = path => createHash('sha256').update(readFileSync(path)).digest('hex');
const paths = [original, candidate].map(path => resolve(path));
const hashes = paths.map(digest);

console.log('role\tsha256\tpadding_bytes\teval_calls\tround\torder\trss_kib\tpeak_kib');
for (const [pad, calls] of [[20, 3000], [520, 3000], [8192, 1000], [8192, 2000]]) {
  const source = "var fragment = 'true #" + 'a'.repeat(pad) + "'\n" +
    'for i in (0 ..< ' + calls + ') { eval $fragment }\n' +
    'write -- ready\nread --raw-line\nwrite -- ok';
  for (let round = 0; round < rounds; ++round) {
    for (const order of [0, 1]) {
      const index = (round + order) % 2;
      const [rss, peak] = await observe(paths[index], source, 'ready');
      console.log([index ? 'candidate' : 'original', hashes[index], pad, calls,
        round + 1, order + 1, rss, peak].join('\t'));
    }
  }
}
assert.deepEqual(paths.map(digest), hashes, 'Executable changed during measurement');
