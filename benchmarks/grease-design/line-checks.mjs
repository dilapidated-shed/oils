import {spawnSync} from 'node:child_process';
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
const [base,patched,...extra]=process.argv.slice(2);
if(!base||!patched||extra.length) throw Error("node line-checks.mjs BASE TRIAL");
const norm=s=>s.replace(/errexit PID [0-9]+/g,'errexit PID <PID>');
const hash=s=>createHash('sha256').update(s).digest('hex');
console.log(['source_byte','line','layout','indent','case','status','stdout_sha256','stderr_without_pid_sha256'].join('\t'));
for (const boundary of [512,1024,8192,32768]) for (const offset of [-1,0,1]) {
  let size=boundary+offset;
  for (const [kind,prefix] of [['long','#'+'x'.repeat(size-2)+'\n'],['dense','\n'.repeat(size)],['unicode','#é\t'+'a'.repeat(size-5)+'\n']]){
    assert.equal(Buffer.byteLength(prefix),size);
    const line=prefix.split('\n').length;
    for(let indent of [0,7])for(let label of ['location','bad-option','missing-command','func']){
      let [source,expected,out]={
        location:['write -- $LINENO',0,line+'\n'],
        'bad-option':['write --a-nonexistent-option foo',2,''],
        'missing-command':['unknown-experiment-name',127,''],
        func:['func sample(x) {\n  write -- $LINENO\n  return (x)\n}\nwrite -- $[sample(42)]',0,(line+1)+'\n42\n']
      }[label];
      let normalized=[];
      for(let bin of [base,patched]){
        const r=spawnSync(bin,['-c',prefix+' '.repeat(indent)+source],{encoding:'utf8',timeout:5000,env:{PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8'}});
        assert.equal(r.status,expected,r.stderr.slice(-160));
        assert.equal(r.stdout,out);
        if(expected)assert(r.stderr.includes('[ -c flag ]:'+line+':'),r.stderr.slice(-160));
        else assert.equal(r.stderr,'');
        normalized.push(norm(r.stderr));
      }
      assert.equal(normalized[0],normalized[1]);
      console.log([size,line,kind,indent,label,expected,hash(out),hash(normalized[0])].join('\t'));
    }
  }
}
