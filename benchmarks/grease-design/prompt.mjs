// Linux, Node 20+, util-linux script. Run with the previous D executable,
// then the candidate D. HOME and the module files live in a temporary directory.
// Only the candidate is a gate. Report signals and preserve both transcripts.
import {spawn,spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync,rmSync,mkdtempSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {resolve,join} from 'node:path';
const bins=process.argv.slice(2).map(s=>resolve(s));
if(bins.length!==2) throw Error('Pass PREVIOUS_D CANDIDATE_D');
const hashes=bins.map(p=>createHash('sha256').update(readFileSync(p)).digest('hex'));
const cwd=mkdtempSync(join(tmpdir(),'grease-prompt-'));
const env={PATH:'/usr/bin:/bin',HOME:cwd,LC_ALL:'C.UTF-8',TZ:'UTC',PS1:'P> ',TERM:'dumb',INPUTRC:'/dev/null',HISTFILE:'/dev/null',SHELL:'/bin/sh'};
const base='ysh P> ';
const outer="try { error outer (code=13) }";
const status='write -- $[_status] $[_error.code]';
const first="func p(io) { return ('ok> ') }";
const bad='<Runtime error: Divide by zero>';
const typed='<Error: renderPrompt() should return Str, got Int> ';
const probes=[];
function add(name,pre,hook,prompt,checks=[['echo sent','sent\n']],pty=false){
 const lines=[...pre,'var renderPrompt = '+hook,...checks.map(c=>c[0]),'exit'];
 const ps=lines.map((_,i)=>i<=pre.length?base:prompt);
 const outputs=lines.map((_,i)=>checks[i-pre.length-1]?.[1]||'');
 const tty=lines.map((line,i)=>ps[i]+line+'\n'+outputs[i]).join('');
 probes.push({name,lines,ps,stdout:outputs.join(''),stderr:ps.join(''),tty,pty});
}
add('direct',[first],'p','ok> ',undefined,true);
add('forward',[first],'p ≫ str','ok> ',undefined,true);
add('reverse',[first],'str ∘ p','ok> ',undefined,true);
add('nested',[first],'identity ≫ (str ∘ p)','ok> ');
add('returns-int',["func n(io) { return (3) }"],'n ≫ identity',typed);
add('failure-short-circuit',["var hits = []","func stop(io) { return (1 / 0) }","func tail(v) { call hits->append(v); return ('bad> ') }"],'stop ≫ tail',bad,[["write -- $[len(hits)]","0\n"]],true);
add('effects-once',["var hits = []","func a(x) { call hits->append('a'); return (x) }","func b(x) { call hits->append('b'); return ('ok> ') }"],'a ≫ b','ok> ',[["write -- $[join(hits, ',')]","a,b\n"],["write -- $[join(hits, ',')]","a,b,a,b\n"]],true);
add('absent',["func clean(io) { try { true }; return ('ok> ') }"],'clean ≫ str','ok> ',[["write -- $[getVar('_status') === null] $[len(_error)]","true\n0\n"]]);
add('registers',[outer,"func f(io) { try { error inner (code=7) }; return ('ok> ') }","func g(p) { return (str(_error.code) ++ p) }"],'f ≫ g','7ok> ',[[status,'13\n13\n']]);
const one='use ./one.ysh',two='use ./two.ysh';
const peek=['write -- $[one.peek()]','9/9\n'];
add('import-alias',[one],'one.touch','F> ',[peek],true);
add('import-wrapper',[one,'func local(io) { return (one.touch(io)) }'],'local','F> ',[peek],true);
add('import-reset',[one,'func local(io) { return (one.mask(io)) }'],'local','0> ',[peek]);
add('import-late',[one,'func local(io) { return (one.touch(io)) }'],'local ≫ str','F> ',[peek]);
add('import-revisit',[one],'one.touch ≫ one.tick','7/7> ',[peek],true);
const observed=['write -- $[one.peek()] $[two.peek()] $[_status] $[_error.code]','9/9\n11/11\n13\n13\n'];
add('two-imports',[one,two,outer],'one.touch ≫ two.touch','F> ',[observed],true);
add('return-import',[one,two,outer],'one.touch ≫ two.touch ≫ one.tick','7/7> ',[observed]);
add('failure-import',[one,two,outer],'one.touch ≫ two.fail',bad,[observed]);
add('two-wrapper',[one,two,outer,'func local(io) { return (two.touch(one.touch(io))) }'],'local','F> ',[observed]);
add('two-repeated',[one,two,outer],'one.touch ≫ two.touch','F> ',[observed,observed]);
add('stage-transfer',[one,two,outer],'one.touch ≫ two.tick','7/7> ',[observed],true);
const wrapped="func wrap(io) { try { error inPrompt (code=3) }; var seen = ''; push-registers { call one.touch(io); setvar seen = two.peek() }; return (seen ++ '-' ++ one.tick(io)) }";
add('save-in-prompt',[one,two,outer,wrapped],'wrap','7/7-3/3> ',[observed]);
add('save-in-composition',[one,two,outer,wrapped],'wrap ≫ str','7/7-3/3> ',[observed]);
const nested="func deep(io) { try { error top (code=3) }; var seen = []; push-registers { call one.touch(io); push-registers { try { error bottom (code=5) }; call seen->append(two.peek()) }; call seen->append(one.peek()) }; call seen->append(two.peek()); return (join(seen, '-') ++ '> ') }";
add('save-twice',[one,two,outer,nested],'deep','5/5-7/7-3/3> ',[observed]);
add('save-twice-in-composition',[one,two,outer,nested],'deep ≫ str','5/5-7/7-3/3> ',[observed]);
function shell(binary,test){
 const p=spawnSync(binary,['--norc','-i'],{cwd,env,encoding:'utf8',input:test.lines.join('\n')+'\n',timeout:6000,killSignal:'SIGKILL'});
 if(p.error)throw p.error;
 return [p.signal||p.status,p.stdout,p.stderr];
}
function terminal(binary,test){
 return new Promise((resolve,reject)=>{
  const p=spawn('/usr/bin/script',['-qefc','exec "$GREASE_BINARY" --norc -i','/dev/null'],{cwd,env:{...env,GREASE_BINARY:binary},timeout:6000});
  let data='',err='',sent=0,rest='';
  p.on('error',reject);
  p.stdin.on('error',e=>{if(e.code!=='EPIPE')reject(e)});
  p.stdout.setEncoding('utf8');
  p.stdout.on('data',buf=>{
   rest+=buf;data+=buf;
   if(sent>=test.lines.length||!rest.endsWith(test.ps[sent]))return;
   rest='';
   p.stdin.write(test.lines[sent++]+'\n');
   if(sent===test.lines.length)p.stdin.end();
  });
  p.stderr.on('data',buf=>{err+=buf});
  p.on('close',(code,signal)=>resolve([signal||code,data.replaceAll('\r\n','\n'),err]));
 });
}
const escape=s=>String(s).replaceAll('\\','\\\\').replaceAll('\n','\\n').replaceAll('\r','\\r').replaceAll('\t','\\t');
try{
 for(const [name,outside] of [['one',9],['two',11]]){
  writeFileSync(join(cwd,name+'.ysh'),[
   'const __provide__ = :| touch peek mask tick fail |',
   'try { error initial (code='+outside+') }',
   "func peek() { return (str(_status) ++ '/' ++ str(_error.code)) }",
   "func touch(x) { try { error inner (code=7) }; return ('F> ') }",
   "func mask(x) { return (str(_status) ++ '> ') }",
   "func tick(x) { return (peek() ++ '> ') }",
   "func fail(x) { try { error inner (code=17) }; return (1 / 0) }",''
  ].join('\n'));
 }
 console.log('mode\tcase\tbinary\tresult\tstatus\tactual_out\tactual_err\twant_out\twant_err\tsha256');
 for(const mode of ['pipe','pty'])for(const test of probes){
  if(mode==='pty'&&!test.pty)continue;
  for(const [i,bin] of bins.entries()){
   const [status,out,err]=mode==='pty'?await terminal(bin,test):shell(bin,test);
   const [a,b]=mode==='pty'?[test.tty,'']:[test.stdout,test.stderr];
   const ok=status===0&&out===a&&err===b;
   if(i&& !ok)process.exitCode=1;
   console.log([mode,test.name,i?'candidate':'previous',ok?'ok':'gap',status,...[out,err,a,b].map(escape),hashes[i]].join('\t'));
  }
 }
}finally{rmSync(cwd,{force:true,recursive:true})}
