// Node 18+, Linux with /proc. Run on a quiet host with real Grease executables.
// node memory.mjs ORIGINAL CANDIDATE [EVEN_ROUNDS=4] > memory.tsv
// Report the whole live process, including allocator and GC effects. VmRSS is
// sampled after all eval calls and before letting the shell finish its read.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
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

function observe(path, source) {
  return new Promise((resolve, reject) => {
    const child = spawn(path, ['-c', source], {
      env: {PATH: '/usr/bin:/bin', LC_ALL: 'C.UTF-8', TZ: 'UTC'},
      timeout: 60000, killSignal: 'SIGKILL'
    });
    let out = '', err = '', sample;
    function fail(error) {
      child.kill('SIGKILL');
      reject(error);
    }
    child.once('error', reject);
    child.stdin.once('error', fail);
    child.stderr.on('data', chunk => { err += chunk; });
    child.stdout.on('data', chunk => {
      out += chunk;
      if (sample || !out.includes('\n')) return;
      try {
        assert.equal(out, 'ready\n');
        const status = readFileSync('/proc/' + child.pid + '/status', 'utf8');
        sample = ['VmRSS', 'VmHWM'].map(field => {
          const row = status.match(new RegExp('^' + field + ':\\s+(\\d+) kB$', 'm'));
          assert(row, 'Missing ' + field + ' in /proc/PID/status');
          return Number(row[1]);
        });
        child.stdin.end('go\n');
      } catch (error) { fail(error); }
    });
    child.once('close', (code, signal) => {
      try {
        assert.equal(signal, null, 'Shell terminated by ' + signal);
        assert.equal(code, 0, err);
        assert.equal(err, '');
        assert.equal(out, 'ready\nok\n');
        assert(sample);
        resolve(sample);
      } catch (error) { reject(error); }
    });
  });
}

console.log('role\tsha256\tpadding_bytes\teval_calls\tround\torder\trss_kib\tpeak_kib');
for (const [pad, calls] of [[20, 3000], [520, 3000], [8192, 1000], [8192, 2000]]) {
  const source = "var fragment = 'true #" + 'a'.repeat(pad) + "'\n" +
    'for i in (0 ..< ' + calls + ') { eval $fragment }\n' +
    'write -- ready\nread --raw-line\nwrite -- ok';
  for (let round = 0; round < rounds; ++round) {
    for (const order of [0, 1]) {
      const index = (round + order) % 2;
      const memory = await observe(paths[index], source);
      console.log([index ? 'candidate' : 'original', hashes[index], pad, calls,
        round + 1, order + 1, ...memory].join('\t'));
    }
  }
}
assert.deepEqual(paths.map(digest), hashes, 'Executable changed during measurement');
