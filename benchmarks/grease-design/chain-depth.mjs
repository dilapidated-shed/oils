// Linux, Node 20+. Run the old and new D binaries with identical stack
// limits. The old binary can die from stack exhaustion. Disable core dumps.
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync, mkdtempSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {resolve,join} from 'node:path';
import {performance} from 'node:perf_hooks';
import assert from 'node:assert/strict';
const paths=process.argv.slice(2).map(p=>resolve(p));
assert.equal(paths.length,2,'Expected previous D and candidate D');
const sha=p=>createHash('sha256').update(readFileSync(p)).digest('hex');
const hashes=paths.map(sha);
const home=mkdtempSync(join(tmpdir(),'grease-depth-'));
const env={HOME:home,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC'};
const stack=readFileSync('/proc/self/limits','utf8').match(/Max stack size\s+(\S+)/)[1];
const depths=[16,256,1024,4096,8192,16384,32768,65536];
const forms=['▷','≫','∘','+'];
function make(op,n,checkCount){
  const f=checkCount?'inc':'str';
  const seed=checkCount?'0':"'x'";
  const expr=op==='+'?'0'+'+1'.repeat(n):op==='▷'?seed+('▷'+f).repeat(n):
    '('+f+(op+f).repeat(n-1)+')('+seed+')';
  return (checkCount?'func inc(x) { return (x + 1) }\n':'')+'var v = '+expr+'\nwrite -- $v\n';
}
try {
 console.log('form\ttrial\tstages\tbytes\tmode\tbinary\tstatus\tms\tstack_bytes\tsha256');
 // Check counted stages separately. str(str(x)) alone cannot detect
 // a dropped stage. Arithmetic is a separate non-flow control.
 for(const count of [true,false])for(const op of count?forms.slice(0,3):forms){
  const active=[true,true];
  for(const n of count?[1,256,2048]:depths){
   const src=make(op,n,count);
   for(let round=0;round<(count?1:3);round++){
    for(const i of round%2?[1,0]:[0,1]){
     if(!active[i])continue;
     const start=performance.now();
     const r=spawnSync(paths[i],['--norc'],{cwd:home,input:src,env,encoding:'utf8',timeout:10000,killSignal:'SIGKILL'});
     const ms=performance.now()-start;
     const wanted=(count||op==='+'?String(n):'x')+'\n';
     const ok=!r.signal&&!r.error&&r.status===0&&r.stdout===wanted&&!r.stderr;
     const result=ok?'ok':r.error?.code||r.signal||'mismatch-'+r.status;
     console.log([op,round+1,n,Buffer.byteLength(src),count?'counted':'depth',i?'candidate':'previous',
       result,ok?ms.toFixed(3):'',stack,hashes[i]].join('\t'));
     if(!ok){
      active[i]=false;
      if(i||count||r.signal!=='SIGSEGV'||r.error)process.exitCode=1;
     }
    }
   }
  }
 }
 assert.deepEqual(hashes,paths.map(sha));
} finally {rmSync(home,{recursive:true,force:true})}
