// Node 20+. Compare textual order with positional-before-named argument effects.
// node arg-order.mjs COMPILED PREVIOUS_D CANDIDATE_D
// Expected source order is an explicit design decision, never assumed for C++.
import {spawnSync} from 'node:child_process';
import assert from 'node:assert/strict';
import {resolve,join} from 'node:path';
import {tmpdir} from 'node:os';
import {createHash} from 'node:crypto';
import {mkdtempSync,rmSync,readFileSync} from 'node:fs';
const bins=process.argv.slice(2,5).map(p=>resolve(p));
assert.equal(bins.length,3,'Pass COMPILED PREVIOUS_D CANDIDATE_D');
const cwd=mkdtempSync(join(tmpdir(),'grease-args-'));
const env={HOME:cwd,TZ:'UTC',LC_ALL:'C.UTF-8',PATH:'/usr/bin:/bin'};
const canonical='abcABC';
function* shuffles(pos='abc',named='ABC',prefix=''){
 if(!pos||!named){yield prefix+pos+named;return}
 yield* shuffles(pos.slice(1),named,prefix+pos[0]);
 yield* shuffles(pos,named.slice(1),prefix+named[0]);
}
function inversions(order,actual){
 let n=0;
 for(const [i,x] of [...order].entries())for(const y of order.slice(i+1))if(actual.indexOf(x)>actual.indexOf(y))n++;
 return n;
}
function program(form,order){
 const args=[...order].map(c=>{
  const expr="t('"+c+"')";
  if(c===c.toUpperCase())return c.toLowerCase().repeat(2)+'='+expr;
  if(form==='spread')return '...['+expr+']';
  if(form==='pipe-spread')return '…['+expr+']';
  return expr;
 });
 const invocation=(form.startsWith('pipe')?"t('s') ▷ f(":"f(t('s'), ")+args.join(', ')+')';
 return [
  "var trail = []", "var target = ''",
  "func t(x) { call trail->append(x); if (x === target) { return (1 / 0) }; return (x) }",
  "func f(seed,p,q,r; aa,bb,cc) { call trail->append(join([seed,p,q,r,aa,bb,cc], '')); return ('ok') }",
  ...['-',...canonical].map(c=>"setvar target = '"+c+"'\nsetvar trail = []\ntry { call "+invocation+" }\nwrite -- $[_error.code] $[join(trail, ',')]")
 ].join('\n');
}
const through=(order,c)=>c==='-'?order:order.slice(0,order.indexOf(c)+1);
try{
 console.log('binary\tform\ttext_order\tfail_at\ttrace\tstatus\tvalue_seen\tinversions\textra_effects\tskipped_effects\tresult\tsha256');
 for(const [i,bin] of bins.entries()){
  const sha=createHash('sha256').update(readFileSync(bin)).digest('hex');
  const forms=['call','spread',...(i?['pipe','pipe-spread']:[])];
  for(const form of forms)for(const order of shuffles()){
   const source=program(form,order);
   const r=spawnSync(bin,['--norc','-c',source],{input:'',encoding:'utf8',timeout:5000,cwd,env});
   if(r.error||r.signal)throw r.error??Error(r.signal);
   assert.equal(r.status,0,r.stderr+'\n'+source);assert.equal(r.stderr,'');
   const lines=r.stdout.trimEnd().split('\n');
   assert.equal(lines.length,14);
   for(const fail of ['-',...canonical]){
    const status=lines.shift(),steps=lines.shift().split(',');
    const received=fail==='-'?steps.pop():'';
    assert.equal(steps.shift(),'s');
    const trace=steps.join('');
    const textual=through(order,fail);
    const actuallyExpected=through(i===2?order:canonical,fail);
    const extra=steps.filter(x=>!textual.includes(x)).length;
    const skipped=[...textual].filter(x=>!trace.includes(x)).length;
    const ok=trace===actuallyExpected&&status===(fail==='-'?'0':'3')&&received===(fail==='-'?'sabcABC':'');
    if(!ok)process.exitCode=1;
    console.log([['compiled','previous','candidate'][i],form,order,fail,trace,status,received,fail==='-'?inversions(order,trace):'',extra,skipped,ok?'ok':'gap',sha].join('\t'));
   }
  }
 }
}finally{rmSync(cwd,{recursive:true,force:true})}
