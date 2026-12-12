// Grease source location costs. Run from an Oils checkout with Node 20+.
// Supply any number of name/path pairs, e.g. base ./old trial ./new.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdirSync,readFileSync,writeFileSync} from 'node:fs';
import {join,resolve} from 'node:path';
const [out,count,...args]=process.argv.slice(2);
const rounds=Number(count);
if (!out || !Number.isSafeInteger(rounds) || rounds < 2 || args.length < 2 || args.length%2)
  throw Error('node source-cost.mjs NEW_DIRECTORY ROUNDS LABEL BINARY [LABEL BINARY ...]');
const bins=[];
for(let i=0;i<args.length;i+=2){
  assert(/^[a-zA-Z0-9_-]+$/.test(args[i]) && !bins.some(b=>b.label===args[i]));
  bins.push({label:args[i],exe:resolve(args[i+1])});
}
const sha=b=>createHash('sha256').update(b).digest('hex');
const identities=()=>bins.map(b=>[b.label,sha(readFileSync(b.exe))]);
const hashes=identities();
mkdirSync(out);
const write=(file,rows)=>writeFileSync(join(out,file+'.tsv'),rows.map(row=>row.join('\t')+'\n').join(''));
write('binaries',[['label','sha256'],...hashes]);
// All four placements preserve total file length. Vary LF density at
// constant bytes. A function always returns before reaching the 'after' text.
const jobs=[];
function add(n,padding,settings){
  for(const [kind,text,where] of settings){
    assert.equal(Buffer.byteLength(text),padding);
    const slot=tag=>tag===where?text:'';
    const src=slot('top')+'func inc(x) {\n'+slot('before')+'return (x + 1)\n'+slot('after')+
        '}\nvar total = 0\nfor i in (0 ..< '+n+') { setvar total += inc(i) }\nwrite -- $total\n'+slot('end');
    jobs.push({n,padding,kind,src,hash:sha(src),result:String(n*(n+1)/2)+'\n'});
  }
}
for(const n of [0,1000]){
  add(n,0,[['short','','end']]);
  for(const pad of [2048,24576]){
    const block='#'+'x'.repeat(pad-2)+'\n';
    add(n,pad,[['control',block,'end'],['header',block,'top'],['executed',block,'before'],
      ['unreachable',block,'after'],['lines',('#'+'x'.repeat(30)+'\n').repeat(pad/32),'top']]);
    // Hold the bytes and the set of punctuation fixed. Only the distance
    // from the end changes. Neither comment can be executed.
    if(n && pad===24576) for(const [tag,chars] of [['at','@'],['separators',';&']]){
      const fill='x'.repeat(pad-2-chars.length);
      add(n,pad,[[tag+'-first','#'+chars+fill+'\n','after'],
                 [tag+'-last','#'+fill+chars+'\n','after']]);
    }
  }
}
const rows=[['round','slot','label','calls','padding','placement','source_sha256','output','us']];
const env={PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC'};
const seq=(xs,k)=>xs.slice(k).concat(xs.slice(0,k));
for(let r=0;r<rounds;r++){
  for(const job of seq(jobs,(7*r)%jobs.length)){
    const order=seq(bins,(Math.floor(r/2)+jobs.indexOf(job))%bins.length);
    if (r%2) order.reverse();
    for (const [slot,b] of order.entries()){
      const start=process.hrtime.bigint();
      const result=spawnSync(b.exe,['-c',job.src],{env,encoding:'utf8',timeout:20000});
      const us=Number(process.hrtime.bigint()-start)/1000;
      if(result.error) throw result.error;
      assert.equal(result.status,0,result.stderr);
      assert.equal(result.stderr,'');
      assert.equal(result.stdout,job.result);
      rows.push([r,slot,b.label,job.n,job.padding,job.kind,job.hash,Number(result.stdout),us]);
    }
  }
  write('observations',rows);
}
assert.deepEqual(identities(),hashes);
const median=xs=>{const a=xs.toSorted((x,y)=>x-y);return (a[Math.floor((a.length-1)/2)]+a[Math.floor(a.length/2)])/2};
const summary=[['calls','padding','placement',...bins.map(b=>b.label+'_ms')]];
for(const job of jobs){
  const samples=rows.slice(1).filter(r=>r[6]===job.hash);
  const times=bins.map(b=>samples.filter(r=>r[2]===b.label).map(r=>r[8]));
  assert(times.every(ds=>ds.length===rounds));
  summary.push([job.n,job.padding,job.kind,...times.map(xs=>(median(xs)/1000).toFixed(3))]);
}
write('medians',summary);
