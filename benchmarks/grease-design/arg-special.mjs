// Node 20+. Generated test sources plus independent effect and result oracles.
// node arg-special.mjs COMPILED PREVIOUS_D CANDIDATE_D > arguments.tsv
import {spawnSync} from 'node:child_process';
import {mkdtempSync,rmSync,readFileSync} from 'node:fs';
import {resolve,join} from 'node:path';
import {tmpdir} from 'node:os';
import {createHash} from 'node:crypto';
const bins=process.argv.slice(2).map(p=>resolve(p));
if(bins.length!==3)throw Error('Pass compiled Grease, previous D and revised D');
const hashes=bins.map(b=>createHash('sha256').update(readFileSync(b)).digest('hex'));
const cwd=mkdtempSync(join(tmpdir(),'grease-extra-args-'));
const env={PATH:'/usr/bin:/bin',HOME:cwd,TZ:'UTC',LC_ALL:'C.UTF-8'};
const pre="var trace = []\nfunc t(x) { call trace->append(x); return (x) }\n";
const fn="func f(x,y; z) { return (x ++ y ++ z) }\nvar got = ''\n";
const cmd="proc show (; x, y; z) { call trace->append(x ++ y ++ z) }\n";
const out="write -- $[join(trace, '')]\n";
const cases=[];
function add(name,code,before,after=before,onlyD=false){
 cases.push({name,code,wants:[before,before,after],onlyD});
}
const forms=[
  ['duplicate',"z=t('a'), t('x'), t('y'), z=t('b')",'xyb','xyab','axyb'],
  ['override',"z=t('a'), t('x'), t('y'); ...{z:t('b')}",'xyb','xyab','axyb'],
  ['override-back',"t('x'), t('y'); ...{z:t('a')}, z=t('b')",'xyb','xyab','xyab'],
  ['empty-pos',"z=t('a'), ...[], t('x'), t('y')",'xya','xya','axy'],
  ['ordered-spread',"t('x'), ...[t('y')]; ...{z:t('a')}",'xya','xya','xya'],
  ['two-pos',"z=t('a'), ...[t('x'), t('y')]",'xya','xya','axy'],
  ['bad-pos',"z=t('a'), ...t('x'), t('y'), z=t('b')",'','x','ax'],
  ['bad-named',"z=t('a'), t('x'), t('y'); ...t('b'), z=t('c')",'','xyab','axyb'],
];
for(const [key,input,result,prior,now] of forms){
 for(const glyph of input.includes('...')?['...','…']:['...']){
  const args=input.replaceAll('...',glyph);
  const name=(glyph==='…'?'key-':'')+key;
  const response=v=>(result?'0':'3')+'\n'+result+'\n'+v+'\n';
  const proc=v=>(result?'0':'3')+'\n'+v+result+'\n';
  add('func-'+name,pre+fn+'try { setvar got = f('+args+') }\nwrite -- $[_error.code] $got\n'+out,response(prior),response(now),glyph==='…');
  add('proc-'+name,pre+cmd+'try { show ('+args+') }\nwrite -- $[_error.code]\n'+out,proc(prior),proc(now),glyph==='…');
 }
}
for(const [key,args,expected] of [
 ['interleaved',"z=t('Z'), t('x'), t('y')",'!yZxZ'],
 ['duplicate',"z=t('a'), t('x'), t('y'), z=t('b')",'!ybxb'],
 ['ordinary',"t('x'), t('y'); z=t('Z')",'!yZxZ'],
 ['skipped-error',"z=1 / 0, t('x'), t('y'), z=t('Z')",'!yZxZ'],
]){
 const show="proc show (; x, y; z) { call trace->append('!'); call io->evalExpr(y); call io->evalExpr(z); call io->evalExpr(x); call io->evalExpr(z) }\n";
 add('lazy-'+key,pre+show+'show ['+args+']\n'+out,expected+'\n');
}
add('lazy-unused',pre+"proc silence (; x, y; z) { call trace->append('!') }\nsilence [z=1 / 0, t('x'), t('y')]\n"+out,"!\n");
add('lazy-failed-demand',pre+"proc fail (; x, y; z) { call trace->append('!'); call io->evalExpr(y); call io->evalExpr(z); call io->evalExpr(x) }\ntry { fail [z=1 / 0, t('x'), t('y')] }\nwrite -- $[_error.code]\n"+out,"3\n!y\n");
add('pipe-factory',pre+fn+"func pick() { call trace->append('!'); return (f) }\nvar result = t('x') ▷ pick()(z=t('a'), …[t('y')]; …{z:t('b')})\nwrite -- $result\n"+out,"xyb\nx!yab\n","xyb\nx!ayb\n",true);
add('pipe-skip-bad-callee',pre+"func fail() { call trace->append('!'); return (1 / 0) }\ntry { call t('x') ▷ fail()(z=t('a'), t('y')) }\nwrite -- $[_error.code]\n"+out,"3\nx!\n",undefined,true);
const esc=s=>s.replaceAll('\\','\\\\').replaceAll('\t','\\t').replaceAll('\n','\\n');
try{
 console.log('case\tbinary\tresult\tstatus\tactual\texpected\tstderr\tprogram\tsha256');
 for(const {name,code,wants,onlyD} of cases)for(const [i,b] of bins.entries()){
  if(onlyD&&!i)continue;
  const r=spawnSync(b,['--norc','-c',code],{encoding:'utf8',cwd,env,input:'',timeout:5000});
  if(r.error||r.signal)throw r.error??Error(r.signal);
  const ok=r.status===0&&r.stdout===wants[i]&&!r.stderr;
  if(!ok)process.exitCode=1;
  console.log([name,['compiled','previous','candidate'][i],ok?'ok':'gap',r.status,esc(r.stdout),esc(wants[i]),esc(r.stderr),esc(code),hashes[i]].join('\t'));
 }
}finally{rmSync(cwd,{recursive:true,force:true})}
