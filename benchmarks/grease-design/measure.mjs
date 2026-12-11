// Run from outside both shells. No parser, decoder, sort or exit policy under
// investigation gets to define the expected result. All -c programs are Grease.
import assert from 'node:assert/strict';
import {spawn,spawnSync} from 'node:child_process';
import {once} from 'node:events';
import {fileURLToPath} from 'node:url';
import {createHash} from 'node:crypto';
import {appendFileSync, closeSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, symlinkSync,
        writeFileSync} from 'node:fs';
import {arch, release, tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {argv, hrtime, platform, version} from 'node:process';
import {measureBasis} from './basis.mjs';

const [output, ...pairs] = argv.slice(2);
if (!output || !pairs.length || pairs.length % 2) {
  throw Error('usage: node measure.mjs NEW_DIRECTORY LABEL EXECUTABLE [LABEL EXECUTABLE ...]');
}
const targets = new Map();
for (let j = 0; j < pairs.length; j += 2) {
  const label = pairs[j];
  assert(/^[a-zA-Z0-9_-]+$/.test(label) && !targets.has(label));
  // Preserve argv[0]. Resolving the last symlink would change the applet!
  targets.set(label, resolve(pairs[j+1]));
}
const bytes = x => Buffer.from(x);
const hex = x => bytes(x).toString('hex');
const sha = x => createHash('sha256').update(x).digest('hex');
const digest = path => sha(readFileSync(path));
const count = (n, fn) => Array.from({length:n}, (_,i) => fn(i));
const distinct = values => new Set(values).size;
const same = (a,b) => bytes(a).equals(bytes(b));
function completeLines(out) {
  const lines = out.toString().split('\n');
  assert.equal(lines.pop(),'','incomplete line');
  return lines;
}
const records = new Map();
mkdirSync(output);
function record(table, fields) {
  if (!records.has(table)) {
    records.set(table, Object.keys(fields));
    writeFileSync(join(output, table+'.tsv'), Object.keys(fields).join('\t')+'\n');
  }
  assert.deepEqual(Object.keys(fields), records.get(table));
  const values = Object.values(fields).map(String);
  assert(!values.some(v => /[\n\t\r]/.test(v) || v === 'NaN' || v === 'undefined'));
  appendFileSync(join(output, table+'.tsv'), values.join('\t')+'\n');
}
const cwd = mkdtempSync(join(tmpdir(), 'grease-measure-'));
const env = {PATH:'/usr/bin:/bin', HOME:cwd, LC_ALL:'C.UTF-8', TZ:'UTC'};
const fingerprints = new Map();
let serial = 0;
function run(shell, family, name, source, {args=[], input='', statuses=[0], stderr=false,gc=false}={}) {
  const start = hrtime.bigint();
  const child = spawnSync(targets.get(shell), ['-c',source,'probe',...args], {
    input:bytes(input), cwd, env:gc?{...env,OILS_GC_STATS:'1'}:env,
    timeout:10000, killSignal:'SIGKILL', maxBuffer:2**20
  });
  const us = Number(hrtime.bigint()-start) / 1000;
  if (child.error) throw child.error;
  const {stdout:out, stderr:err, status} = child;
  const id = ++serial;
  record('observations', {id,shell,family,name,status,us,source_sha256:sha(source),
    argv_sha256:sha(args.map(a=>a+'\0').join('')), input_bytes:bytes(input).length,
    input_sha256:sha(input), output_bytes:out.length, output_sha256:sha(out),
    stdout_hex:out.length <= 256 ? hex(out) : '-', stderr_hex:hex(err)||'-'});
  assert(statuses.includes(status), family+'/'+name+' exited '+status+' '+err);
  if (!stderr) assert.equal(err.length,0,family+'/'+name+' unexpected stderr '+err);
  return {id, out, err, status, us};
}

// Equal or different outputs are properties of the chosen observation channel.
// A many-to-one projection can be exactly right for a caller.
function transport(shell) {
  for (const n of [2,4,6]) {
    const inputs = count(2**(n-1), mask => {
      const args = ['a'];
      for (let k=0; k<n-1; k++) {
        if (mask & (1<<k)) args.push('a');
        else args[args.length-1] += '\na';
      }
      return args;
    });
    for (const [mode, sep] of [['lf','\n'],['nul','\0']]) {
      const src = mode === 'lf' ? 'write -- @ARGV' : String.raw`write --sep b'\y00' --end b'\y00' -- @ARGV`;
      const wire = inputs.map((args,i) => {
        const {out} = run(shell,'frame',[mode,n,i].join('-'),src,{args});
        assert(same(out,args.join(sep)+sep));
        return hex(out);
      });
      record('framing',{shell,mode,tokens:n,inputs:inputs.length,outputs:distinct(wire),
        bytes_per_message:wire[0].length/2});
    }
  }
  const inputs = [0,1,2,4].flatMap(k => ['', '\0'].map(z => 'a'+z+'b'+'\n'.repeat(k)));
  for (const [mode,src] of [
    ['substitution','var s = $(/bin/cat); write --end "" -- "$s"'],
    ['captureStdout',"write --end '' -- $[io.captureStdout(^( /bin/cat ))]"],
    ['captureAll',"var r = io.captureAll(^( /bin/cat )); write --end '' -- $[r.stdout]"],
    ['readAll',"read --all; write --end '' -- $_reply"]
  ]) {
    let exact=0, normalized=0, removed=0;
    const results = inputs.map((input,i) => {
      const {out} = run(shell,'capture',mode+'-'+i,src,{input});
      exact += same(out,input);
      normalized += same(out,'ab');
      removed += bytes(input).length-out.length;
      return hex(out);
    });
    record('capture',{shell,mode,inputs:inputs.length,outputs:distinct(results),
      byte_exact:exact,token_exact:normalized,net_bytes_removed:removed});
  }
}

function patterns(shell) {
  for (const side of ['Start','End']) {
    const test = side === 'Start' ? 'startsWith' : 'endsWith';
    for (const [style,pat] of [['ab',"'a' | 'b'"],['ba',"'b' | 'a'"],['group',"('a' | 'b')"]]) {
      for (const gap of [0,1,2,8,64,512,4096]) {
        for (const letter of ['a','b','c']) {
          const pad = 'x'.repeat(gap);
          const s = side === 'Start' ? pad+letter+'Q' : 'Q'+letter+pad;
          const should = gap === 0 && letter !== 'c';
          const want = should ? 'Q' : s;
          const src = "var p = / "+pat+" /; var s = ARGV[0]; write -- $[s."+test+"(p)] $[s.trim"+side+"(p)]";
          const {id,out} = run(shell,'affix',[side,style,gap,letter].join('-'),src,{args:[s]});
          const [flag,got,tail,...extra] = out.toString().split('\n');
          assert(['true','false'].includes(flag) && tail === '' && !extra.length);
          record('affix',{shell,id,side,style,gap,letter,predicate_wrong:+(flag!==String(should)),
            trim_wrong:+(got!==want),extra_removed:want.length-got.length});
        }
      }
    }
  }
  // Independent finite language. Vary grouping without changing intended membership.
  const words = ['','a','b','z','az','bz','aQ','xbz','azQ','xbzQ','cz','abz'];
  for (const part of ['@choice','(@choice)']) {
    const src = "var choice = / 'a' | 'b' /; var p = / %start "+part+
      " 'z' %end /; for s in (ARGV) { if (s ~ p) { write -- $s } }";
    const {out,id} = run(shell,'splice',part,src,{args:words});
    const got = completeLines(out);
    assert(distinct(got)===got.length && got.every(word=>words.includes(word)));
    const wanted = ['az','bz'];
    record('splice',{shell,id,part,words:words.length,
      false_positives:got.filter(x=>!wanted.includes(x)).length,
      false_negatives:wanted.filter(x=>!got.includes(x)).length});
  }
  for (const [name,s,pat,want] of [['literal-dollar','f$x',"'$'",false],
    ['line-end','a\nx',"'a' ; reg_newline",false], ['real-end','a\na',"'a' ; reg_newline",true]]) {
    const {out,id} = run(shell,'suffix',name,"write $[ARGV[0].endsWith(/ "+pat+" /)]",{args:[s]});
    assert(/^(true|false)\n$/.test(out.toString()));
    record('suffix',{shell,id,name,absolute_end:want,observed:out.toString().trim()});
  }
}

function dictionaries(shell) {
  for (const size of [4,16,64]) {
    const keys = count(size,i=>'k'+i);
    for (const pos of [0,1,size/2,size-1]) {
      const source = 'var d = {'+keys.map((k,i)=>k+': '+i).join(', ')+"}; call d->erase('"+
        keys[pos]+"'); write -- @[keys(d)]";
      const {out,id} = run(shell,'erase',size+'-'+pos,source);
      const got = completeLines(out);
      const expected = keys.filter((_,i)=>i!==pos);
      // An ordering score is meaningless if keys go missing.
      assert.deepEqual([...got].sort(),[...expected].sort());
      const order=got.map(x=>expected.indexOf(x));
      let inversions=0;
      for (let i=0;i<order.length;i++)
        for (let j=0;j<i;j++) inversions += order[j]>order[i];
      record('erase',{shell,id,size,pos,inversions,pairs:order.length*(order.length-1)/2});
    }
  }
}

function numbers(shell) {
  for (const n of [0n,2n**53n+1n,2n**63n-1n,2n**63n,2n**64n,2n**100n,-(2n**63n),-(2n**63n)-1n]) {
    for (const path of ['literal','decimal','json','json8']) {
      const reader = path==='json'?'fromJson':'fromJson8';
      const writer = path==='json'?'toJson':'toJson8';
      const input = path==='literal'?String(n):"int('"+n+"')";
      const extra = path.startsWith('json')?
        '; var encoded = '+writer+'(n); write -- $encoded; write -- $['+reader+'(encoded)]':'';
      const {out,id,status} = run(shell,'number',path+'-'+n,'var n = '+input+'; write -- $n'+extra,
        {statuses:[0,2,3,4],stderr:true});
      const lines = completeLines(out);
      const result = lines.some(x=>x!==String(n))?'changed':
        status!==0 ? ['input-rejected','write-rejected','read-rejected'][lines.length]:
        lines.length===(extra?3:1)?'exact':'incomplete';
      record('numbers',{shell,id,path,n,status,result});
    }
  }
}

function faults(shell) {
  const failed = ['exit 140','exit 141','exit 142','exit 0','/usr/bin/yes'];
  for (const pipefail of [false,true]) for (const enabled of [false,true]) {
    for (const producer of failed) for (const last of ['drain-none','failed','flip']) {
      const option = on=>on?'--set':'--unset';
      const set = on=>'shopt '+option(on)+' sigpipe_status_ok';
      const consumer = last==='flip'?set(!enabled):last==='failed'?'false':'/usr/bin/head -c 0';
      const src = 'shopt --unset errexit; shopt '+option(pipefail)+' pipefail; '+set(enabled)+
        '; '+producer+' | '+consumer+'; echo $? @_pipeline_status';
      const {id,out,err} = run(shell,'pipeline',[+pipefail,+enabled,producer,last].join('-'),src,{stderr:true});
      assert(/^\d+ \d+ \d+\n$/.test(out.toString()));
      const [scalar,first,second] = out.toString().trim().split(' ').map(Number);
      record('pipeline',{shell,id,pipefail,enabled,producer,last,scalar,first,second,
        diagnostic_bytes:err.length,core_message:+err.includes('core dumped')});
    }
  }
  for (const sites of [2,4,8,16]) {
    const reports = count(sites,k=>{
      const src = 'var v = [1,2]\n'+count(sites,i=>'write $[v['+(i===k?9:0)+']]').join('\n');
      const {out,err,status} = run(shell,'location',sites+'-'+k,src,{statuses:[3],stderr:true});
      assert(status===3 && same(out,'1\n'.repeat(k)) && /index out of range/i.test(err.toString()));
      return err.toString();
    });
    const located = reports.filter((s,i)=>s.includes('[ -c flag ]:'+(i+2)+':')).length;
    record('location',{shell,sites,distinct_stderr:distinct(reports),legacy_line_tags:located,
      total_stderr_bytes:reports.reduce((n,x)=>n+bytes(x).length,0)});
  }
}

function lookup(shell) {
  // The two executables accept the same argument and disagree by one LF.
  // Replacement is visible to an ordinary directory walk in either mode.
  for (const change of ['PATH','creation']) {
    for (const period of [0,8,4,2,1,'event']) for (let cut=1;cut<16;cut++) {
      const dir = ['overlay',shell,change,period,cut].join('-');
      mkdirSync(join(cwd,dir));
      const lines = ["setvar ENV.PATH = '"+(change==='PATH'?'one':dir+':one')+"'"];
      let resets=0;
      for (let i=0;i<16;i++) {
        if (i===cut) lines.push(change==='PATH'?"setvar ENV.PATH = 'two'":
          '/bin/ln -s /usr/bin/printf '+dir+'/greaseMark');
        if (period==='event'?i===cut:period && i && !(i%period)) {
          lines.push('hash -r');
          resets++;
        }
        lines.push("type -P greaseMark; greaseMark X; write -n '|'");
      }
      const {out,id} = run(shell,'lookup',[change,period,cut].join('-'),lines.join('\n'));
      const parts = out.toString().split('|');
      assert.equal(parts.pop(),'');
      assert.equal(parts.length,16);
      let stale=0, reflectionWrong=0, disagreement=0;
      for (const [i,part] of parts.entries()) {
        const end = part.indexOf('\n');
        const path = part.slice(0,end);
        const marker = part.slice(end+1);
        const old = 'one/greaseMark';
        const next = (change==='PATH'?'two':dir)+'/greaseMark';
        assert([old,next].includes(path) && ['X','X\n'].includes(marker));
        const expected = i<cut?old:next;
        const actual = marker==='X\n'?old:next;
        stale += actual!==expected;
        reflectionWrong += path!==expected;
        disagreement += actual!==path;
      }
      record('lookup',{shell,id,change,period,cut,resets,calls:16,changed_calls:16-cut,
        stale,reflectionWrong,disagreement});
    }
  }
}

function io(shell) {
  // Vary the requested bound independently of the actual input. Only the
  // mycpp runtime supplies this counter. Absence does not mean zero.
  for (const requested of [4096,65536,1048576]) for (const delivered of [0,4096]) {
    const input = 'x'.repeat(delivered);
    const source = 'read --num-bytes '+requested+'; write --end "" -- "$_reply"';
    const {id,out,err} = run(shell,'capacity',requested+'-'+delivered,source,{input,stderr:true,gc:true});
    assert(same(out,input));
    const allocated = /^bytes allocated\s+=\s+(\d+)$/m.exec(err.toString());
    assert(!err.length || allocated);
    record('capacity',{shell,id,requested,delivered,mycpp_allocated_bytes:allocated?.[1]??'unavailable'});
  }
  for (const n of [0,1,7,15,16,17]) {
    const input='x'.repeat(n);
    const src='shopt --unset errexit; read --num-bytes 16; echo $?; write --end "" -- "$_reply"; /bin/cat >&2';
    const {id,out,err} = run(shell,'short','n'+n,src,{input,stderr:true});
    const [status,data] = out.toString().split('\n');
    assert(/^\d+$/.test(status) && data===input.slice(0,16) && same(err,input.slice(16)));
    record('short',{shell,id,n,status,shortfall:16-data.length,remaining:err.length});
  }
}

// Classify runtime costs only when output is correct.
// Alternate shell and strategy order by replicate.
function timings() {
  const names = [...targets.keys()];
  for (let trial=0;trial<7;trial++) {
    const shells = trial%2?[...names].reverse():names;
    function compare(family,n,variants,input,expected,args=[]) {
      for (const [mode,src] of trial%2?[...variants].reverse():variants) {
        for (const shell of shells) {
          const {id,out,us} = run(shell,family,[mode,n,trial].join('-'),src,{input,args});
          assert(same(out,expected),family+' output changed at '+id);
          record('timings',{shell,id,family,mode,n,trial,us});
        }
      }
    }
    compare('startup',0,[['true','true'],['write','write --end "" -- ""']],'','');
    // Equal byte count. A comment moves across the loop boundary.
    for (const n of [0,1000]) for (const pad of [64,8192]) {
      const comment = '#'+'x'.repeat(pad)+'\n';
      const init = 'var sum = 0\n';
      const start = 'for i in (0..<'+n+') {\n';
      const body = 'setvar sum += 1\n}\nwrite $sum';
      compare('loop-'+pad,n,[['outside',init+comment+start+body],
        ['inside',init+start+comment+body]],'',n+'\n');
    }
    for (const n of [8,1024,16384,65536]) {
      const line = 'x'.repeat(n)+'\n';
      const rest = 'NEXT\0line\n';
      const suffix = '; write --end "" -- "$_reply"; /usr/bin/printf "#"; /bin/cat';
      compare('handoff',n,[['line','read --raw-line --with-eol'+suffix],
        ['count','read --num-bytes '+(n+1)+suffix]],line+rest,line+'#'+rest);
    }
    for (const n of [128,2048,8192]) for (const stride of [1,64]) {
      const s = ('x'.repeat(stride-1)+',').repeat(n/stride);
      if (!trial) for (const shell of names) for (const sep of ["','","/ ',' /"]) {
        const source = "var chunks = ARGV[0].split("+sep+"); write -- @chunks";
        const {out} = run(shell,'fields',[stride,n,sep].join('-'),source,{args:[s]});
        assert(same(out,s.replaceAll(',','\n')+'\n'));
      }
      compare('split-'+stride,n,[["literal","write $[len(ARGV[0].split(','))]"],
        ["eggex","write $[len(ARGV[0].split(/ ',' /))]"]],'',(n/stride+1)+'\n',[s]);
    }
  }
}

function cpu(shell) {
  for (const where of ['self','forkwait']) for (const n of [0,30000]) {
    const body = '{ for i in (0..<'+n+') { true } }';
    const source = 'times; time '+(where==='self'?'':'forkwait ')+body+'; times';
    const {out,id,err,us} = run(shell,'accounting',where+'-'+n,source,{stderr:true});
    const values = [...out.toString().matchAll(/(\d+)m(\d+\.\d+)s/g)].map(m=>60000*m[1]+Math.round(1000*m[2]));
    const report = [...err.toString().matchAll(/^(real|user|sys)\s+(\d+\.\d+)$/gm)];
    assert.equal(values.length,8);
    assert.deepEqual(report.map(m=>m[1]),['real','user','sys']);
    const delta = i=>values[i+4]-values[i]+values[i+5]-values[i+1];
    record('accounting',{shell,id,where,n,elapsed_us:us,
      reported_cpu_ms:Math.round(1000*(+report[1][2]+ +report[2][2])),
      self_delta_ms:delta(0),waited_delta_ms:delta(2)});
  }
}

const publishProgram = fileURLToPath(new URL('publish.grease',import.meta.url));

// The child cannot see the final verdict until the observer has read the
// public name. An existing reader retains its descriptor across the rename.
async function publication(shell) {
  const payload = Buffer.alloc(16384,65);
  for (const prefix of [0,1,1024,4096,8192,12288,16384]) {
    for (const verdict of ['commit','abort']) {
      const dir = mkdtempSync(join(cwd,'publish-'));
      const visible = join(dir,'visible');
      writeFileSync(join(dir,'payload'),payload);
      writeFileSync(visible,'');
      const child = spawn(targets.get(shell),[publishProgram,String(prefix),dir],
        {env,cwd,timeout:10000,killSignal:'SIGKILL'});
      const closed = once(child,'close');
      let marker='', errors='', before, descriptor;
      child.stderr.on('data',chunk=>{errors+=chunk;});
      child.stdout.on('data',chunk=>{
        marker+=chunk;
        if (marker==='ready') {
          before = readFileSync(visible);
          descriptor = openSync(visible,'r');
          child.stdin.end(verdict+'\n');
        }
      });
      const [status] = await closed;
      assert.equal(errors,'');
      assert.equal(marker,'ready');
      assert.equal(status,verdict==='commit'?0:23);
      const after = readFileSync(visible);
      const held = readFileSync(descriptor);
      closeSync(descriptor);
      assert(before.equals(payload.subarray(0,prefix)));
      assert(after.equals(verdict==='commit'?payload:before));
      assert(held.equals(before));
      record('publication',{shell,prefix,verdict,status,bytes:payload.length,early:before.length,
        reopened:after.length,held_descriptor:held.length,early_sha256:sha(before),final_sha256:sha(after)});
    }
  }
}

try {
  for (const [dir,exe] of [['one','echo'],['two','printf']]) {
    mkdirSync(join(cwd,dir));
    symlinkSync('/usr/bin/'+exe,join(cwd,dir,'greaseMark'));
  }
  for (const [shell,exe] of targets) {
    fingerprints.set(shell,digest(exe));
    record('environment',{shell,sha256:fingerprints.get(shell),platform,release:release(),arch:arch(),
      node:version,observer_sha256:digest(new URL('measure.mjs',import.meta.url)),
      basis_sha256:digest(new URL('basis.mjs',import.meta.url)),publish_sha256:digest(publishProgram)});
    await publication(shell);
    measureBasis(shell,run,record);
    transport(shell);
    patterns(shell);
    dictionaries(shell);
    numbers(shell);
    faults(shell);
    lookup(shell);
    io(shell);
    cpu(shell);
  }
  timings();
  for (const [shell,exe] of targets) assert.equal(digest(exe),fingerprints.get(shell));
  for (const name of [...records.keys()].sort()) {
    record('manifest',{name,sha256:digest(join(output,name+'.tsv'))});
  }
  console.log('Recorded '+serial+' command invocations plus the publication trials. Inspect each axis separately.');
} finally {
  rmSync(cwd,{recursive:true,force:true});
}
