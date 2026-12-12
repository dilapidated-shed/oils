// Run in the Oils checkout. Pass a fresh results directory, the D binaries,
// and the Grease checkout containing examples/. Defaults to ten paired runs.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';

const [dir, base, trial, grease, rounds = '10', ...rest] = process.argv.slice(2);
const n = Number(rounds);
if (!grease || rest.length || !Number.isSafeInteger(n) || n < 2 || n % 2)
  throw Error('node workloads.mjs NEW_DIRECTORY BASE TRIAL GREASE_CHECKOUT [EVEN_PAIRS]');
const binaries = [resolve(base), resolve(trial)];
const example = name => join(resolve(grease), 'examples', name + '.ysh');
const record = [
  ['android.timestamp_ns', '123456789'],
  ['android.x_m_per_s2', '1.25'], ['android.y_m_per_s2', '-2.5'], ['android.z_m_per_s2', '9'],
  ['residual_direction.defined', 'true'], ['residual_direction.quaternion.real', '0'],
  ['screen.x_m_per_s2', '1'], ['screen.y_m_per_s2', '2'], ['screen.z_m_per_s2', '3']
].map(pair => pair.join('\t')+'\n').join('');
const sensor = [example('accelerometer-inspection')];
const labels = Array.from({length:24}, (_,i) => 'Track '+i+' — Straße');
const args = `use stdlib/ysh/args.ysh --pick parser parseArgs
parser (&spec) {
  flag -v --verbose (Bool)
  flag -n --count (Int, default=3)
  arg src
  arg dst
  rest more
}
for src in (ARGV) {
  var opts = parseArgs(spec, ['-v', src, '-n', '9', 'out', 'a', 'b'])
  write -- $[opts.verbose] $[opts.src] $[opts.dst] $[opts.count] $[join(opts.more, ',')]
}`;
const lines = Array.from({length:193}, (_,i) => i%7 ? 'clé '+i+'\t"sample"\\' : '');
const grouped = [];
for (let i=0; i<lines.length; i+=16) grouped.push(JSON.stringify(lines.slice(i, i+16)));
const page = Buffer.alloc(4096, 0xa5);
page.write('fragment');
const changed = Buffer.from(page);
changed.write('pensieve');
mkdirSync(dir);
const home = mkdtempSync(join(tmpdir(), 'grease-workloads-'));
const mapped = join(home,'page'), reserve = join(home,'reserve');
const jobs = [
  {name:'argv24', argv:['-c',args,'argv',...labels],
    out:labels.map(s=>'true\n'+s+'\nout\n9\na,b\n').join('')},
  {name:'json193', argv:['-c','source stdlib/ysh/stream.ysh\nslurp-by (16)'],
    input:lines.join('\n')+'\n', out:grouped.join('\n')+'\n'},
  {name:'ib-page', argv:[example('ib-mapped-index'),mapped], out:'IB mapped-index proof passed\n',
    setup(){writeFileSync(mapped,page)}, check(){assert(readFileSync(mapped).equals(changed))}},
  {name:'reserve', argv:[example('fallocate-keep-size'),reserve], out:'keep-size fallocate proof passed\n',
    setup(){rmSync(reserve,{force:true}); writeFileSync(reserve,''); assert.equal(statSync(reserve).blocks,0)},
    check(){const s=statSync(reserve); assert.equal(s.size,0); assert(s.blocks>0,'no blocks reserved')}},
  {name:'sensor', argv:sensor, input:record+'compact.encode_status\tok\n',
    out:'android.x_m_per_s2=1.25\ncompact.encode_status=ok\nscreen=1,2,3\nPASS Grease consumed accelerometer inspection\n'},
  {name:'missing-status', argv:sensor, input:record, status:5,
    out:'compact accelerometer encoding was not ok: \n'}
];
const env={PATH:'/usr/bin:/bin',HOME:home,LC_ALL:'C.UTF-8',TZ:'UTC'};
const hashes=()=>[...binaries, ...['accelerometer-inspection','ib-mapped-index','fallocate-keep-size'].map(example),
  'stdlib/ysh/args.ysh','stdlib/ysh/stream.ysh'].map(path =>
  [path,createHash('sha256').update(readFileSync(path)).digest('hex')]);
function run(job,i) {
  job.setup?.();
  const start = process.hrtime.bigint();
  const r=spawnSync(binaries[i],job.argv,{input:job.input??'',env,timeout:15000});
  const ms=Number(process.hrtime.bigint()-start)/1e6;
  if (r.error) throw r.error;
  assert.equal(r.status,job.status??0,job.name+' '+r.stderr);
  assert.equal(r.stderr.length,0,r.stderr.toString());
  assert.deepEqual(r.stdout,Buffer.from(job.out),job.name+' stdout');
  job.check?.();
  return ms;
}
const median=xs=>{const sorted=xs.toSorted((a,b)=>a-b);return (sorted[n/2-1]+sorted[n/2])/2};
const tsv=rows=>rows.map(row=>row.join('\t')).join('\n')+'\n';
const save=(file, rows)=>writeFileSync(join(dir,file+'.tsv'),tsv(rows));
const rows=[['workload','pair','first','base_ms','trial_ms','trial_minus_base_ms']];
const summary=[['workload','pairs','base_median_ms','trial_median_ms','paired_delta_median_ms','delta_MAD_ms','trial_faster_pairs']];
try {
  const before=hashes();
  for(const job of jobs){run(job,0); run(job,1)}
  for(let k=0;k<n;k++)for(let j=0;j<jobs.length;j++){
    const job=jobs[(j+k)%jobs.length], first=(k+jobs.indexOf(job))%2, ms=[];
    for(const i of [first,1-first]) ms[i]=run(job,i);
    rows.push([job.name,k+1,first?'trial':'base',...ms,ms[1]-ms[0]]);
  }
  for(const job of jobs) {
    const data=rows.slice(1).filter(row=>row[0]===job.name);
    const values=col=>data.map(row=>row[col]);
    const delta=values(5), m=median(delta);
    summary.push([job.name,n,...[median(values(3)),median(values(4)),m,median(delta.map(x=>Math.abs(x-m)))].map(v=>v.toFixed(3)),delta.filter(x=>x<0).length]);
  }
  assert.deepEqual(hashes(),before);
  save('inputs',[['path','sha256'],...before]); save('pairs',rows); save('summary',summary);
  process.stdout.write(tsv(summary));
} finally {rmSync(home,{force:true,recursive:true})}
