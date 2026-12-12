// Observation of binding time, independent of callback order.
// Run from any directory, passing D, compiled and optionally a second compiled shell.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync,mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';
// The optional mode predicts a distinct, deliberately defective binary.
// The expected column always refers to the intended operator semantics.
const early=process.argv[2]==='--early-control';
const bins=process.argv.slice(early?3:2).map(p=>resolve(p));
assert(bins.length>=2);
const dir=mkdtempSync(join(tmpdir(),'case-bind-'));
const env={HOME:dir,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC',ASAN_OPTIONS:'detect_leaks=0'};
const variants=[
 ['prefix','step(swap(input()))',0],
 ['reverse','(step ∘ swap)(input())',0],
 ['forward','(swap ≫ step)(input())',0],
 ['mixed','input() ▷ swap ≫ step',1],
 ['pipe','input() ▷ swap ▷ step',2]
];
const names=['old','middle','last'];
const values=[14,104,8];
const choices=['keep',...names];
const edit=which=>which==='keep'?'':'setglobal step = '+which+'; ';
const selected=(which,prior)=>which==='keep'?prior:which;
console.log('shell\tform\tinitial\tinput_sets\tswap_sets\texpected\tactual\tcalled\tcase\tbinary_sha256\tsource');
try{
 for(const [i,b] of bins.entries()){
  const sha=createHash('sha256').update(readFileSync(b)).digest('hex');
  for(const [label,expr,phase] of i?[variants[0]]:variants){
   for(const a of choices)for(const z of choices){
    const slots=['old',selected(a,'old'),selected(z,selected(a,'old'))];
    const called=slots[phase],v=values[names.indexOf(called)];
    const src=[
     'var trace = []',
     ...names.map((name,j)=>"func "+name+"(x) { call trace->append('"+name+"'); return (x "+['+ 10','+ 100','* 2'][j]+") }"),
     "var step = old",
     "func input() { call trace->append('input'); "+edit(a)+"return (3) }",
     "func swap(x) { call trace->append('swap'); "+edit(z)+"return (x + 1) }",
     'write -- $['+expr+']', 'write -- @trace', 'setvar step = old', 'setvar trace = []',
     'case ('+v+') { ('+expr+') { echo hit } (else) { echo miss } }','write -- @trace'
    ].join('\n');
    const r=spawnSync(b,['--norc','-c',src],{env,cwd:dir,input:'',encoding:'utf8',timeout:5000});
    if(r.error||r.signal)throw r.error??Error(r.signal);
    const actual=r.stdout.trimEnd().split('\n');
    assert.equal(r.status,0,label+' '+a+' '+z+' '+r.stderr);
    assert.equal(r.stderr,'');
    const observed=early&&i===0&&label==='pipe'?'old':called;
    const prediction=values[names.indexOf(observed)];
    assert.deepEqual(actual,[String(prediction),'input','swap',observed,v===prediction?'hit':'miss','input','swap',observed]);
    console.log([i?'compiled'+i:'D',label,'old',a,z,v,actual[0],actual[3],actual[4],sha,expr].join('\t'));
   }
  }
 }
}finally{rmSync(dir,{recursive:true,force:true})}
