// Node 20+ on Linux. invisible.mjs COMPILED PARENT_D [REVISED_D] [--require-utf8] [--check-key-errors]
// Deliberately insert one code point after each key. No input-device claims.
// PATH names only an empty directory. All commands in clean programs are builtins.
import assert from 'node:assert/strict';
import {isUtf8} from 'node:buffer';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdirSync,mkdtempSync,readFileSync,rmSync,writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';
const checkKeys=process.argv.includes('--check-key-errors');
const strict=checkKeys||process.argv.includes('--require-utf8');
const bins=process.argv.slice(2).filter(x=>x!=='--require-utf8'&&x!=='--check-key-errors').map(x=>resolve(x));
assert(bins.length===3||(!strict&&bins.length===2));
const hashes=()=>bins.map(x=>createHash('sha256').update(readFileSync(x)).digest('hex'));
const before=hashes(), home=mkdtempSync(join(tmpdir(),'audit-keys-'));
const marks=['','\ufe0e','\ufe0f','\u200d','\u200b'];
const hex=c=>c.codePointAt(0).toString(16).toUpperCase();
const show=x=>JSON.stringify(x).replace(/[\ufe0e\ufe0f\u200d\u200b]/gu,c=>'\\u'+hex(c));
const names=['a.txt','b.txt'], mixed=[...names,...marks.slice(1).map(m=>'a'+m+'.txt')];
const expr=[
 ['multiply','×','2 @ 3','6'],['ascii-multiply','*','2 @ 3','6'],
 ['pipe','▷','2 @ str','2'],['then','≫','(len @ str)([1,2])','2'],
 ['compose','∘','(str @ len)([1,2])','2'],['spread','…','len(@[[1,2]])','2'],
 ['line-start','⊢',"'a' ~ / @ 'a' /",'true'],['line-end','⊣',"'a' ~ / 'a' @ /",'true'],
 ['input-start','⟪',"'a' ~ / @ 'a' /",'true'],['input-end','⟫',"'a' ~ / 'a' @ /",'true'],
 ['repeat','⋆',"'' ~ / 'a' @ /",'true']
];
const commands=[
 ['and','∧','true @ write -- yes','yes\n'],['or','∨','false @ write -- yes','yes\n'],
 ['negate','¬','@ false',''],['open','⟦','@ x ⟧',''],['close','⟧','⟦ x @','']
];
const tests=[
 ...expr.map(([n,k,t,out])=>['expr',n,k,'write -- $['+t+']',out+'\n']),
 ...commands.map(t=>['cmd',...t]),
 ...['plain','mixed'].flatMap(mode=>[['glob','✱'],['ascii-glob','*']].map(([n,k])=>[mode,n,k,'write -- @.txt'])),
 ...[...new Set([...expr,...commands,['glob','✱']].map(x=>x[1]))].map(k=>['quoted','literal',k,"write -- '@'"])
];
const env={HOME:home,PATH:join(home,'empty'),TZ:'UTC',LC_ALL:'C.UTF-8'};
const ordered=xs=>[...xs].sort().join('\n')+'\n';
let failed=0;
try{
 for(const name of ['empty','plain','mixed'])mkdirSync(join(home,name));
 for(const [d,files] of [['plain',names],['mixed',mixed]])for(const f of files)writeFileSync(join(home,d,f),'');
 console.log('engine\tclass\tprobe\tkey\tsuffix\tstatus\teffect\tdiag_utf8\tnames_codepoint\tsuffix_byte0\treported_byte0\tcaret_col0\tsuffix_scalar0\tmatches\tunmodified_matches\tstdout\tstderr\tstderr_hex\tsource\tsha256');
 for(const [i,bin] of bins.entries())for(const [cls,probe,key,t,want] of tests)for(const mark of marks){
  const glob=cls==='plain'||cls==='mixed', wildcard=glob&&(i>0||key==='*');
  const s=t.replace('@',key+mark), pre=t.split('@')[0]+key;
  const r=spawnSync(bin,['--norc','-c',s],{
   argv0:(cls==='cmd'?'osh':'ysh')+(i?'-d':''),input:'',env,timeout:5000,
   cwd:glob?join(home,cls):home});
  if(r.error||r.signal)throw r.error||Error(r.signal);
  const out=r.stdout.toString(), err=r.stderr.toString(), utf8=isUtf8(r.stderr);
  const files=cls==='plain'?names:mixed;
  const expect=cls==='quoted'?key+mark+'\n':!glob?want:wildcard?ordered(files.filter(f=>f.endsWith(mark+'.txt'))):key+mark+'.txt\n';
  const returned=out.split('\n').filter(Boolean);
  const match=glob?returned.filter(f=>files.includes(f)).length:'-';
  const correct=r.status===0&&!err&&(wildcard?ordered(returned)===expect&&out.endsWith('\n'):out===expect);
  const diagnostic=r.status===2&&!out&&!!err;
  const baseUnsupported=!i&&cls==='expr'&&key!=='*';
  const effect=baseUnsupported?'unsupported-key':diagnostic?'rejected':
   /[Cc]ommand .*not found/.test(err)?'lookup-failed':glob&&!wildcard&&correct?'literal-key':
   wildcard&&correct&&mark?(match?'subset':'empty'):correct?'as-written':err?'diagnostic':'changed';
  const caret=err.split('\n').find(l=>/^ *\^~* *$/.test(l));
  const caretColumn=caret&&err.includes('  '+s+'\n')?caret.indexOf('^')-2:'-';
  const numeric=/\bat byte (\d+)/.exec(err)?.[1]??'-';
  const mentions=mark&&err?Number(err.toUpperCase().includes('U+'+hex(mark))):'-';
  if((!mark&&!baseUnsupported&&!correct)||(cls==='quoted'&&!correct)||
     (mark&&cls==='expr'&&!diagnostic)||(strict&&i===2&&err&&!utf8))failed++;
  // The revised D grammar rejects marked operator glyphs. ASCII * stays a
  // byte-preserving path wildcard, and quoted data must always survive.
  if(checkKeys&&i===2&&mark&&cls!=='quoted'){
   if(glob&&key==='*'){if(!correct)failed++}
   else if(!diagnostic||mentions!==1||Number(numeric)!==Buffer.byteLength(pre)||caretColumn!==Buffer.byteLength(pre))failed++;
  }
  console.log([['compiled','previous','candidate'][i],cls,probe,key,mark?'U+'+hex(mark):'none',r.status,effect,
   err?Number(utf8):'-',mentions,mark?Buffer.byteLength(pre):'-',numeric,caretColumn,mark?[...pre].length:'-',
   match,wildcard?files.length:'-',show(out),show(err),r.stderr.toString('hex'),show(s),before[i]].join('\t'));
 }
 assert.deepEqual(hashes(),before);
 if(failed){console.error(failed,'unexpected control or encoding results');process.exitCode=1}
}finally{rmSync(home,{recursive:true,force:true})}
