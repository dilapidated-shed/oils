// Linux, Node 18+. Observe one live process. The subject writes one line,
// waits for input and acknowledges it. Timings include process startup.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {readFileSync} from 'node:fs';

export function observe(path, source, answer) {
  return new Promise((resolve, reject) => {
    const start = process.hrtime.bigint();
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
        const ms = Number(process.hrtime.bigint() - start)/1e6;
        assert.equal(out, answer + '\n');
        const status = readFileSync('/proc/' + child.pid + '/status', 'utf8');
        sample = ['VmRSS', 'VmHWM'].map(field => {
          const row = status.match(new RegExp('^' + field + ':\\s+(\\d+) kB$', 'm'));
          assert(row, 'Missing ' + field + ' in /proc/PID/status');
          return Number(row[1]);
        });
        sample.push(ms);
        child.stdin.end('go\n');
      } catch (error) { fail(error); }
    });
    child.once('close', (code, signal) => {
      try {
        assert.equal(signal, null, 'Shell terminated by ' + signal);
        assert.equal(code, 0, err);
        assert.equal(err, '');
        assert.equal(out, answer + '\nok\n');
        assert(sample);
        resolve(sample);
      } catch (error) { reject(error); }
    });
  });
}
