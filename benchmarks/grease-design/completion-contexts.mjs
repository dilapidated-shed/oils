// Node 20+, Linux and util-linux script. Pass three binaries, in order.
// The oracle requires preservation of the pending command. An incomplete
// body may suggest a variable. Quotes and escapes do not permit expansion.
// For commands and paths, preserve indentation on the actual physical line.
import {spawn} from 'node:child_process';
import {mkdtempSync,rmSync,writeFileSync,readFileSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {tmpdir} from 'node:os';
const bins=process.argv.slice(2).map(path=>resolve(path));
if (bins.length!==3) throw Error('supply compiled, parent and trial paths');
const dir=mkdtempSync(join(tmpdir(),'completion-contexts-'));
const env={HOME:dir,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC',PS1:'FIRST> ',
  TERM:'dumb',INPUTRC:'/dev/null',HISTFILE:'/dev/null',ASAN_OPTIONS:'detect_leaks=0'};
const names=['compiled','parent','trial'];
const clean=s=>s.replaceAll('\\','\\\\').replaceAll('\t','\\t').replaceAll('\r','\\r')
  .replaceAll('\n','\\n').replaceAll('\u0007','\\a');

function tty(bin,lines){
  return new Promise((resolve,reject)=>{
    const p=spawn('/usr/bin/script',['-qefc','exec "$CASE_BINARY" --norc -i','/dev/null'],
      {cwd:dir,env:{...env,SHELL:'/bin/sh',CASE_BINARY:bin},timeout:6000});
    let data='',rest='',index=0,ended=false,err='',prompts='';
    p.once('error',reject);
    p.stdin.on('error',e=>{if(!ended)reject(e)});
    p.stdout.setEncoding('utf8');
    p.stdout.on('data',x=>{
      rest+=x;
      data+=x;
      if(ended || !rest.endsWith('> ')) return;
      prompts+=rest.endsWith('ysh FIRST> ')?'P':'C';
      rest='';
      if(index===lines.length){ended=true;p.stdin.end('exit\n')}
      else p.stdin.write(lines[index++]+'\n');
    });
    p.stderr.on('data',x=>err+=x);
    p.once('close',(code,signal)=>{
      if(signal || err || !ended)reject(Error(JSON.stringify({signal,err,code,data})));
      else resolve({status:code,prompts,data:data.replaceAll('\r\n','\n')});
    });
  });
}

function row(mode,key,i,ok,expected,actual){
  if(i===2 && !ok)process.exitCode=1;
  console.log([mode,key,names[i],ok?'ok':'gap',clean(expected),clean(actual)].join('\t'));
}
const start="var pineapple = 'fruit'";
const bare="write -- $pinea\t";
const register=["suggest() { echo hit >> calls; COMPREPLY=(fruit); }","complete -F suggest echo"];
const single=["suggest() { echo hit >> calls; COMPREPLY=(); }","complete -F suggest echo"];
const cases=[
 ['top',[start,bare],"fruit"],
 ['if',[start,"if (true) {",bare,"}"],"fruit"],
 ['proc',[start,"proc f {",bare,"}","f"],"fruit"],
 ['func',[start,"func f() {",bare,"return (1)","}","write -- $[f()]"],"fruit\n1"],
 ['ysh-for',[start,"for x in ([1]) {",bare,"}"],"fruit"],
 ['cd-block',[start,"cd . {",bare,"}"],"fruit"],
 ['continuation',[start,"write -- \\",'$pinea\t'],"fruit"],
 ['capture',[start,"write -- $(",bare,")"],"fruit"],
 ['nested',[start,"if (true) {","  case ('z') {","    ('z') {",bare,"    }","  }","}"],"fruit"],
 ['heredoc',[start,"cat <<END",bare,"END"],"write -- fruit"],
 ['try',[start,"try {",bare,"}"],"fruit"],
 ['then',[start,"if true; then",bare,"fi"],"fruit"],
 ['do',[start,"for i in a b; do",bare,"done"],"fruit\nfruit"],
 ['registered',[...register,"echo fr\t"],"fruit",1],
 ['registered-try',[...register,"try {","echo fr\t","}"],"fruit",1],
 ['registered-arm',[...register,"case ('z') {","  ('z') { echo fr\t }","}"],"fruit",1],
 ['registered-standalone',[...register,"case ('z') {","  ('z') {","    echo fr\t","  }","}"],"fruit",1],
 ['registered-empty',[...single,"case ('z') {","  ('z') {","    echo fr\t","  }","}"],"fr",1],
];
try{
 console.log('mode\tcase\tbinary\tresult\texpected\tactual');
 const witness=join(dir,'calls');
 for(const [name,lines,expected,calls=0] of cases){
   for(const i of [0,1,2]){
     writeFileSync(witness,'');
     const v=await tty(bins[i],lines);
     const observed=readFileSync(witness,'utf8');
     const ok=v.status===0 && v.data.endsWith('\n'+expected+'\nysh FIRST> exit\n')
       && observed==='hit\n'.repeat(calls) && (!v.data.includes('\x07')||name==='registered-empty');
     row('pty',name,i,ok,expected+' ('+calls+' callbacks)',v.data+'calls='+observed);
   }
 }
}finally{rmSync(dir,{recursive:true,force:true})}
