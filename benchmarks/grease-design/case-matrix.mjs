// node case-matrix.mjs PINNED_COMPILED_YSH CURRENT_D PATCHED_D
// The table records failures of the parent even when a candidate fixes them.
import {spawnSync} from 'node:child_process';
import {resolve} from 'node:path';
import {mkdtempSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
const bins=process.argv.slice(2).map(x=>resolve(x));
if(bins.length!==3) throw Error('supply compiled, parent, and patched binaries');
const home=mkdtempSync(tmpdir()+'/grease-case-');
const env={PATH:'/usr/bin:/bin',TZ:'UTC',LC_ALL:'C.UTF-8',HOME:home,ASAN_OPTIONS:'detect_leaks=0'};
const tests=[];
const good={r:"u'\\r'",n:"u'\\n'",t:"u'\\t'",y7a:"'z'","u{7a}":"'z'","U{7a}":"'z'","'":'"\'"','"':"'\"'",'\\':"u'\\\\'"};
const bad=['0','a','b','e','f','v','q','x7a','y7','u{}','u{1234567}'];
for(const key of [...Object.keys(good),...bad]){
  const subject=good[key]??"'z'";
  for(const where of ['first','same','next','pipe','nested','func','proc']){
    const wrap=where==='nested'?'(\\'+key+')':'\\'+key;
    const prefix=where==='pipe'?"('never') | ":where==='same'||where==='next'?
      "('never') { echo wrong }"+(where==='same'?' ':'\n'):'';
    const result=w=>where==='func'?"return ('"+w+"')":'echo '+w;
    let src='case ('+subject+') { '+prefix+'('+wrap+') { '+result('hit')+' } (else) { '+result('miss')+' } }';
    if(where==='func')src="func run() {\n"+src+"\n}\nwrite -- $[run()]";
    if(where==='proc')src="proc run {\n"+src+"\n}\nrun";
    tests.push([where,key,src,key in good?0:2,key in good?'hit\n':'']);
  }
}
for(const [name,src,status,out] of [
 ['shell',"echo \\r",2,''],
 ['arm-body',"case ('z') { ('z') { echo \\r } }",2,''],
 ['arm-sub',"case ('z') { ($(echo \\r)) { echo hit } }",2,''],
 ['subshell',"(echo \\r)",2,''],
 ['escaped-star',"case ('*') { ('*') { echo \\* } }",0,'*\n'],
 ['func-atom',"func result() { return ('}') }\nwrite -- $[result()]",0,'}\n'],
 ['after',"case ('z') { ('a') { echo wrong } }\necho \\r",2,''],
])tests.push(['control',name,src,status,out]);
try{
  console.log(['where','atom','wanted','ref','current','trial','script'].join('\t'));
  for(const [where,key,source,status,out] of tests){
    const results=bins.map(bin=>{
      const v=spawnSync(bin,['--norc','-c',source],{env,encoding:'utf8',timeout:6000});
      if(v.error) throw v.error;
      if(v.signal)throw Error(v.signal);
      return v.status===status && v.stdout===out && (status?!!v.stderr:!v.stderr)?'ok':
        v.status+' '+JSON.stringify(v.stdout)+' '+JSON.stringify(v.stderr.trim().split('\n').at(-1));
    });
    if(results[0]!=='ok'||results[2]!=='ok')process.exitCode=1;
    console.log([where,key,status,...results,JSON.stringify(source)].join('\t'));
  }
}finally{rmSync(home,{recursive:true,force:true})}
