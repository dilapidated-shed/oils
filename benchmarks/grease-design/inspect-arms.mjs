// From an Oils checkout, compare source reports against compiled Grease.
// node inspect-arms.mjs COMPILED_YSH PARENT_D TRIAL_D > inspection.tsv
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {existsSync, mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';
const bins=process.argv.slice(2).map(x=>resolve(x));
if(bins.length!==3)throw Error('Expected compiled, parent D and trial D');
const digest=x=>createHash('sha256').update(x).digest('hex');
const hashes=()=>bins.map(b=>digest(readFileSync(b)));
const before=hashes();
const home=mkdtempSync(join(tmpdir(),'grease-inspect-'));
const env={HOME:home,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC',ASAN_OPTIONS:'detect_leaks=0'};
const commands={ast:['-n','--ast-format','abbrev-text'],tokens:['--tool','tokens']};
const cases=[];
const add=(name,script,witness,type='ast',expect='match')=>cases.push({name,script,witness,type,expect});
const bodies=[
 ['cr',"u'\\r'",'\\r','Char_OneChar'],['lf',"u'\\n'",'\\n','Char_OneChar'],
 ['tab',"u'\\t'",'\\t','Char_OneChar'],['slash',"r'\\'",'\\\\','Char_OneChar'],
 ['apos',"\u0022'\u0022","\\'",'Char_OneChar'],['dquote',"'\"'",'\\"','Char_OneChar'],
 ['yhex',"'z'",'\\y7a','Char_YHex'],['lower',"'z'",'\\u{7a}','Char_UBraced'],
 ['upper',"'z'",'\\U{7a}','Char_UBraced']
];
for(const [key,subject,atom,id] of bodies){
  const marker='(Const '+id+' _)';
  add('var-'+key,'var x = '+atom,marker);
  add('tuple-'+key,'var x = ('+atom+', 1)','left:<'+id+' ');
  for(const [kind,prefix] of [['first',''],['inline',"('other') { echo wrong } "],
      ['newline',"('other') { echo wrong }\n"],['pipe',"('other') | "]]){
    add(kind+'-'+key,'case ('+subject+') { '+prefix+'('+atom+') { echo yes } (else) { echo no } }',marker);
  }
  add('func-'+key,'func f() {\ncase ('+subject+') { ('+atom+") { return ('yes') } (else) { return ('no') } }\n}",marker);
}
for(const [tag,s,marker] of [
  ['unicode',"u'a\\rb\\n'","Char_OneChar"],['binary',"b'\\y7a\\n\\u{1a}'","Char_YHex"],
  ['braced',"u'\\u{7a}'","Char_UBraced"],['mixed',"b'a\\t\\y7a-\\u{7a}'","Char_YHex"],
  ['raw',"r'\\r'","Left_RSingleQuote"],['plain',"'a'","Left_SingleQuote"],
  ['raw-empty',"r''","Left_RSingleQuote"],['empty',"u''","Left_USingleQuote"],
  ['byte-zero',"b'\\y00'","Char_YHex"],['line',"u'a\nb\\n'","Char_OneChar"],
  ['backslash',"b'\\\\'","Char_OneChar"],['quoted',"u'\\'\\\"'","Char_OneChar"],
  ['upper-quoted',"u'\\U{7a}'","Char_UBraced"],['slash-quoted',"b'\\/'","Char_OneChar"],
  ['escaped',"b'\\b\\f\\n\\r\\t'","Char_OneChar"],
]){
  const family=s[0]==="'"?'(SQ ':'Left_'+s[0].toUpperCase()+'SingleQuote';
  add('word-'+tag,'echo '+s,family);
  add('expression-'+tag,'var x = '+s,family);
  if (tag!=='plain') add('tuple-'+tag,'var x = ('+s+', 1)','left:<'+family+' ','ast','shared');
  add('tokens-'+tag,'echo '+s,marker,'tokens');
}
add('tokens-runs',"echo u'a\\u{7a}\\tb' r'\\n' b'\\y41\\r'",'Char_YHex','tokens');
add('tokens-multibyte',"echo u'é\\r字\\t'",'Char_OneChar','tokens');
add('tokens-mixed',"echo u'\\r' | cat",'Char_OneChar','tokens');
add('tokens-redirect',"echo u'\\r' >sentinel",'Char_OneChar','tokens');
add('tokens-escaped-zero',"echo u'\\\\0'",'Char_OneChar','tokens');
add('tokens-zero-code',"echo u'\\u{0}'",'Char_UBraced','tokens');
add('tuple-left-nested',"var x = ((\\u{7a}, 1), 2)",'left:<Char_UBraced ');
for(const prefix of ['u','b']){
 const invalid=prefix+"'x\\0y'";
 add('illegal-'+prefix+'-command','echo '+invalid,'OILS-ERR-11','ast','reject');
 add('illegal-'+prefix+'-expression','var x = '+invalid,'OILS-ERR-11','ast','reject');
 add('illegal-'+prefix+'-tokens','echo '+invalid,'OILS-ERR-11','tokens','reject');
}
add('usual-case',"case ('z') { ('z') { echo yes } }",'case_arg.YshExpr');
add('no-eval',"case ('z') { (\\r) { touch sentinel } (else) { touch sentinel } }",'pat.YshExprs');
add('shell-escape','echo \\*','Lit_EscapedChar','tokens');
add('shell-tree','echo \\*','word_part.EscapedLiteral');
add('token-no-eval',"touch sentinel u'\\n'",'Char_OneChar','tokens');
add('partial-case',"case (u'\\r') { (\\r) { echo yes } }",'Char_OneChar','tokens','unsupported');
add('partial-usual',"case ('z') { ('z') { echo yes } }",'KW_Case','tokens','unsupported');
const run=(bin,args)=>{
  const r=spawnSync(bin,args,{cwd:home,env,input:'',timeout:8000,maxBuffer:1<<20});
  if(r.error)throw r.error;
  assert.equal(r.signal,null);
  assert(!existsSync(join(home,'sentinel')),'Inspection executed a command');
  return r;
};
const same=(a,b)=>a.status===b.status&&a.stdout.equals(b.stdout)&&a.stderr.equals(b.stderr);
// Normalize only the address of the one shared delimiter. Keep layout,
// token spelling, number of references, status and diagnostics exact.
function shared(r) {
 const text=r.stdout.toString('utf8');
 const refs=/left:\.\.\.0x[0-9a-f]+/g;
 if((text.match(refs)||[]).length!==1) return null;
 return {...r,stdout:Buffer.from(text.replace(refs,'left:...token'))};
}
const fmt=(a,b)=>{
  if(same(a,b))return 'match';
  if(b.status!==0)return b.status+' '+b.stderr.toString().trim().split('\n').at(-1);
  const i=a.stdout.findIndex((x,i)=>x!==b.stdout[i]);
  return 'diff '+JSON.stringify(b.stdout.toString('utf8',Math.max(0,i-6),Math.max(i+60,60)));
};
try{
 console.error('binary sha256 (reference parent trial)',...before);
 console.log('probe\ttype\texpect\treference_status\tparent\ttrial\tresult\treference_stdout_sha256\treference_stderr_sha256');
 for(const {name,script,witness,type,expect} of cases){
  const [ref,base,trial]=bins.map(bin=>run(bin,[...commands[type],'-c',script]));
  const validated=expect==='reject'?ref.status===2&&!ref.stdout.length&&ref.stderr.includes(witness):
    ref.status===0&&ref.stdout.includes(witness);
  const ok=validated&&(expect==='match'?same(ref,trial):
    expect==='reject'?trial.status===2&&!trial.stdout.length&&trial.stderr.length>0:
    expect==='shared'?!!shared(ref)&&!!shared(trial)&&same(shared(ref),shared(trial)):
    trial.status===2&&!trial.stdout.length&&trial.stderr.includes('Token output is not yet translated'));
  if(!ok)process.exitCode=1;
  console.log([name,type,expect,ref.status,fmt(ref,base),ok&&expect==='shared'?'same after ID normalization':fmt(ref,trial),ok?expect:'FAIL',digest(ref.stdout),digest(ref.stderr)]
    .map(v=>String(v).replaceAll('\t','\\t')).join('\t'));
 }
 assert.deepEqual(hashes(),before);
}finally{rmSync(home,{recursive:true,force:true})}
