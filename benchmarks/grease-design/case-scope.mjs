// node case-scope.mjs COMPILED BASE TRIAL ... > checked.tsv
// Compare status and all stdout bytes to independently stated answers.
// BASE is diagnostic, not a gate. Errors must include a diagnostic.
import {spawnSync} from 'node:child_process';
import {mkdtempSync,rmSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {tmpdir} from 'node:os';
const bins=process.argv.slice(2).map(b=>resolve(b));
if(bins.length<3)throw Error('Pass compiled Grease, baseline D and at least one trial D');
const rows=[];
const good=(name,src,expected='hit\n')=>rows.push([name,src,0,expected]);
const bad=(name,src)=>rows.push([name,src,2,'']);
const body=inner=>'func f(x) { '+inner+' }\nwrite -- $[f(1)]';
const one=(action,after='return (x)')=>'case (x) { (1) { '+action+' } }; '+after;
good('argument',body(one('setvar x += 1')),'2\n');
good('earlier-local',body('var a = 0; '+one('setvar a = 42','return (a)')),'42\n');
good('arm-local',body(one('var b = 7; return (b)')),'7\n');
good('arm-before-later',body('case (x) { (1) { var z = 3 } (else) { setvar z = 4 } }; return (z)'),'3\n');
good('proc-local',"proc f (x) { case (x) { ('x') { var b = 7; write -- $b } } }\nf x",'7\n');
good('proc-argument',"proc f (x) { case (x) { ('x') { setvar x = 3; write -- $x } } }\nf x",'3\n');
bad('undeclared',body(one('setvar missing = 1')));
bad('redeclaration',body(one('var x = 2')));
bad('unreachable',body('case (x) { (1) { return (42) } (else) { setvar missing = 1 } }; return (0)'));
bad('no-prefire','echo before; if (false) { echo inside; case (1) { (1) { echo ok } (2) { var = 2 } } }; echo after');
good('func-in-proc',"proc other { func test() { case (1) { (1) { return (1) } }; return (0) }\nwrite -- $[test()] }\nother",'1\n');
good('proc-in-func',"func other() { proc say { case (1) { (1) { return 0 } } }\nsay; return (0) }\nwrite -- $[other()]",'0\n');
const arm=(subject,pattern)=>'case ('+subject+') { ('+pattern+') { echo hit } (else) { echo miss } }';
for(const [name,pat] of [['hex','\\x7a'],['class','[\\x7a]'],['capture','<capture \\x7a>']])
  good('embedded-eggex-'+name,arm('true',"('z' ~ / "+pat+' /)'));
for(const c of ['*','#','|',' ',':',')'])
  good('array-'+c.codePointAt(0),arm('1','len(:| \\'+c+' |)'));
good('shell-capture',arm("'*'",'$(echo \\*)'));
bad('shell-capture-rejected',arm("'q'",'$(echo \\q)'));
good('shell-after-escape',arm("'*'","'*'")+'\necho \\*','hit\n*\n');
rows.push(['shell-after-rejected',arm("'*'","'*'")+'\necho \\r',2,'hit\n']);
bad('unwrapped-comparison',arm('true',"'z' ~ / \\y7a /"));
good('wrapped-comparison',arm('true',"('z' ~ / \\y7a /)"));
bad('unwrapped-equality',arm('true','len([\\U{7a}]) === 1'));
good('wrapped-equality',arm('true','(len([\\U{7a}]) === 1)'));
for(const c of ['q','r','x7a','U{7a}','y7a','\\'])
  bad('dict-key-'+c,arm('1','len({\\'+c+':1})'));
good('expr-key',arm('1','len({[\\r]:1})'));
good('expr-value',arm('1','len({key:\\r})'));
for(const [letter,hex] of [['μ','3bc'],['🚀','1F680']])for(const u of ['u','U']){
  good('class-'+u+hex,"write -- $['"+letter+"' ~ / [\\"+u+'{'+hex+'}] /]','true\n');
}
const home=mkdtempSync(join(tmpdir(),'case-check-'));
const env={PATH:'/usr/bin:/bin',HOME:home,LC_ALL:'C.UTF-8',TZ:'UTC',ASAN_OPTIONS:'detect_leaks=0'};
try{
  console.log(['case','status','answer',...bins.map((_,i)=>i===0?'compiled':i===1?'base':'trial'+(i-1)),'source'].join('\t'));
  for(const [name,source,status,out] of rows) {
    const cells=bins.map((bin,i)=>{
      const r=spawnSync(bin,['--norc','-c',source],{env,cwd:home,input:'',timeout:5000});
      if(r.error||r.signal)throw r.error??Error(r.signal);
      const ok=r.status===status&&r.stdout.equals(Buffer.from(out))&&!!r.stderr.length===!!status;
      if(!ok&&i!==1)process.exitCode=1;
      return ok?'ok':JSON.stringify([r.status,r.stdout.toString(),r.stderr.toString().trimEnd().split('\n').at(-1)]);
    });
    console.log([name,status,JSON.stringify(out),...cells,JSON.stringify(source)].join('\t'));
  }
}finally{rmSync(home,{recursive:true,force:true})}
