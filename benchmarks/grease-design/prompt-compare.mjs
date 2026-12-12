// Compare the effect of one interactive prompt on observable error codes.
// node prompt-compare.mjs COMPILED PREVIOUS_D CANDIDATE_D > prompt-compare.tsv
// A shell may expose shared registers or module-specific ones. Within each
// shell the register view immediately before the prompt must be restored.
import {spawnSync} from 'node:child_process';
import {mkdtempSync,rmSync,writeFileSync,readFileSync} from 'node:fs';
import {resolve,join} from 'node:path';
import {tmpdir} from 'node:os';
import {createHash} from 'node:crypto';
const bins=process.argv.slice(2).map(b=>resolve(b));
if(bins.length!==3)throw Error('Pass the compiled, previous D and candidate D executables');
const hashes=bins.map(b=>createHash('sha256').update(readFileSync(b)).digest('hex'));
const cwd=mkdtempSync(join(tmpdir(),'prompt-compare-'));
const env={PATH:'/usr/bin:/bin',HOME:cwd,TZ:'UTC',PS1:'P> ',TERM:'dumb',LC_ALL:'C.UTF-8',INPUTRC:'/dev/null',HISTFILE:'/dev/null'};
const forms=[
 ['direct','local','','F> '],
 ['alias','one.touch','','F> '],
 ['one-wrapper','wrap','one.touch(io)','F> '],
 ['two-wrapper','wrap','two.touch(one.touch(io))','F> '],
 ['come-back','wrap','one.touch(two.touch(one.touch(io)))','F> '],
 ['local-middle','wrap','one.touch(local(two.touch(io)))','F> '],
 ['fail-wrapper','wrap','two.fail(one.touch(io))',null]
];
try{
 for(const [mod,start] of [['one',9],['two',11]]){
  writeFileSync(join(cwd,mod+'.ysh'),[
   'const __provide__ = :| check touch fail |',
   'try { error initial (code='+start+') }',
   'func check() { return (str(_error.code)) }',
   "func touch(arg) { try { error inner (code=7) }; return ('F> ') }",
   "func fail(arg) { try { error inner (code=17) }; return (1 / 0) }",''
  ].join('\n'));
 }
 const observed='write -- $[one.check()] $[two.check()] $[_error.code]';
 console.log('case\tbinary\tresult\tinitial\tafter\tchanged_registers\tstatus\tstderr\tsha256');
 for(const [name,hook,body,prompt] of forms)for(const [i,b] of bins.entries()){
  const lines=['use ./one.ysh','use ./two.ysh',
    "func local(arg) { try { error inner (code=19) }; return ('F> ') }",
    ...body?['func wrap(io) { return ('+body+') }']:[],
    'try { error initial (code=13) }',observed,'var renderPrompt = '+hook,observed,'exit',''];
  const r=spawnSync(b,['--norc','-i'],{cwd,env,timeout:6000,encoding:'utf8',input:lines.join('\n')});
  if(r.error||r.signal)throw r.error??Error(r.signal);
  const values=r.stdout.trim().split('\n'),before=values.slice(0,3),after=values.slice(3);
  const changes=before.filter((v,j)=>v!==after[j]).length;
  const expected=prompt===null?/zero/i.test(r.stderr):r.stderr===('ysh P> '.repeat(lines.length-3)+prompt.repeat(2));
  const ok=r.status===0&&values.length===6&&before.join(',')===(i?'9,11,13':'13,13,13')&&changes===0&&expected;
  if(!ok&&i!==1)process.exitCode=1;
  console.log([name,['compiled','previous','candidate'][i],ok?'ok':'gap',before.join(','),after.join(','),changes,r.status,r.stderr.replaceAll('\n','\\n').replaceAll('\t','\\t'),hashes[i]].join('\t'));
 }
}finally{rmSync(cwd,{recursive:true,force:true})}
