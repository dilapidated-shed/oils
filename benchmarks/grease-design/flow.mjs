// node flow.mjs NEW_YSH_D COMPILED_YSH [OLD_YSH_D]
// stdout is TSV. Verification failures cause a nonzero exit.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';

const [candidate, compiled, old] = process.argv.slice(2);
if (!candidate || !compiled || process.argv.length > 5) {
  throw Error('usage: node flow.mjs NEW_YSH_D COMPILED_YSH [OLD_YSH_D]');
}
const inputs = [-3, 0, 4];
const coefficients = [-2, -1, 0, 1, 2];
const functions = coefficients.flatMap(a => coefficients.map(b => ({a, b})));
const prefix = ['g(f(x))', 'f(g(x))'];
const candidateForms = ['g(f(x))', 'x ▷ f ▷ g', '(f ≫ g)(x)', '(g ∘ f)(x)',
                        'f(g(x))', 'x ▷ g ▷ f', '(g ≫ f)(x)', '(f ∘ g)(x)'];

function emit(kind, subject, metric, value) {
  console.log([kind, subject, metric, value].join('\t'));
}

// Use a positive-indexed name to keep negative signs out of identifiers.
const definitions = functions.map(({a,b}, i) =>
  `func h${i}(x) { return (x * (${a}) + (${b})) }`
).join('\n');
const rows = [];
const apply = (f, x) => f.a * x + f.b;
for (const [i, f] of functions.entries()) {
  for (const [j, g] of functions.entries()) {
    for (const x of inputs) {
      rows.push({i, j, x, forward:apply(g, apply(f, x)), reverse:apply(f, apply(g, x))});
    }
  }
}

function checkShell(name, path, forms) {
  let total = 0;
  const histogram = new Map();
  let worst = 0;
  emit('shell', name, 'sha256', createHash('sha256').update(readFileSync(path)).digest('hex'));
  for (const i of functions.keys()) {
    const expected = rows.filter(r => r.i === i);
    const loops = functions.map((_,j) => {
      const words = forms.map(form => '$[' + form.replace(/\b[fg]\b/g,
        key => key === 'f' ? 'h' + i : 'h' + j) + ']');
      return `for x in ([${inputs.join(', ')}]) { write -- ${words.join(' ')} }`;
    });
    const {status,stdout,stderr,error} = spawnSync(path, ['-c', [definitions,...loops].join('\n')],
      {encoding:'utf8', timeout:30000});
    if (error) throw error;
    assert.equal(status, 0, stderr);
    const lines = stdout.split('\n');
    assert.equal(lines.pop(), '');
    assert.equal(lines.length, expected.length * forms.length);
    for (const [k, r] of expected.entries()) {
      const observations = lines.slice(k * forms.length, (k + 1) * forms.length);
      for (const [h, observed] of observations.entries()) {
        const truth = h < forms.length / 2 ? r.forward : r.reverse;
        assert.equal(observed, String(truth), `${name} f=${i} g=${r.j} x=${r.x} ${forms[h]}`);
      }
      const error = Math.abs(Number(observations[0]) - Number(observations[forms.length / 2]));
      histogram.set(error, (histogram.get(error) ?? 0) + 1);
      worst = Math.max(worst, error);
      total += error;
    }
  }
  for (const form of forms) emit('verified',name,form,rows.length);
  for (const [distance,count] of [...histogram].sort((a,b) => a[0] - b[0]))
    emit('reversal',name,'rows_abs_error_' + distance,count);
  emit('reversal',name,'mean_abs_error',total / rows.length);
  emit('reversal',name,'max_abs_error',worst);
  // Slopes agree in both orders. The intercept difference is independent of x.
  const commuting = rows.filter(r => r.x === 0 && r.forward === r.reverse).length;
  assert.equal(histogram.get(0), commuting * inputs.length);
  emit('reversal',name,'indistinguishable_ordered_pairs',commuting);
  emit('reversal',name,'ordered_pairs',functions.length ** 2);
}

console.log('kind\tsubject\tmetric\tvalue');
checkShell('candidate-D', candidate, candidateForms);
checkShell('compiled-prefix', compiled, prefix);
if (old) checkShell('old-D-prefix', old, prefix);
// Fixed expressions have the same mathematical effect. Source counts describe
// this spelling only. Neither code points nor UTF-8 bytes measure typing time.
for (const form of candidateForms.slice(0, 4)) {
  emit('spelling',form,'code_points',[...form].length);
  emit('spelling',form,'utf8_bytes',Buffer.byteLength(form));
  let depth = 0, peak = 0;
  for (const c of form) {
    if (c === '(') peak = Math.max(peak, ++depth);
    if (c === ')') --depth;
  }
  emit('spelling',form,'max_paren_depth',peak);
}
