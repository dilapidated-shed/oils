// node eval-checks.mjs COMPILED_YSH BASELINE_D [TRIAL_D ...] > eval.tsv
// Exercise the string builtin. Only the escaped closures use io->eval.
// Compare the full D diagnostic bytes, plus independently specified source
// labels. Compiled Grease also includes the outer source and a second caret.
import {spawnSync} from 'node:child_process';
import {mkdtempSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';
const bins=process.argv.slice(2).map(x=>resolve(x));
if (bins.length<2) throw Error('expected compiled ysh, baseline D, optional D trials');
const raw=String.raw;
const site='try { eval $code }\nwrite -- $[_error.code]\n';
const bad=raw`var code = u'echo hi\necho \\r'`+'\n';
const label=(line,source='[ -c flag ]')=>'[ eval arg at line '+line+' of '+source+' ]';
const cases=[
  ['operand-count',`shopt -u simple_eval_builtin
eval
write -- $?
eval -- echo one two
eval -- "echo ok"
eval -- ""
write -- $?`, '0\none two\nok\n0\n'],
  ['bindings',`var n = 0
for i in (0 ..< 3) { eval 'setvar n += i + 1; write -- $i $n' }`, '0\n1\n1\n3\n2\n6\n'],
  ['locals',`var code = 'write -- $x'
proc show (x) { eval $code }
show first
show second`, 'first\nsecond\n'],
  ['closure',`var saved = []
proc stash (x) { eval 'call saved->append(^(write -- $x $LINENO))' }
stash first
stash second
for i in (0 ..< 3) { eval "echo $i" }
call io->eval(saved[1])
call io->eval(saved[0])`, '0\n1\n2\nsecond\n1\nfirst\n1\n'],
  ['definitions',`eval 'func saved(x) { return (x + 1) }'
eval 'proc emit { write -- $[saved(41)] }'
for code in (['echo ok', '', 'echo z']) { eval $code }
emit`, 'ok\nz\n42\n'],
  ['vary-code',raw`for code in (['echo x', r'echo \r', 'echo y', r'echo \r', '']) {
  try { eval $code }
  write -- $[_error.code]
}`, 'x\n0\n2\ny\n0\n2\n0\n',[label(2)+':1',label(2)+':1']],
  ['vary-option',raw`for mode in (['-u', '-s', '-u']) {
  shopt $mode no_parse_backslash
  try { eval r'echo \r' }
  write -- $[_error.code]
}`, 'r\n0\n2\nr\n0\n',[label(3)+':1']],
  ['repeat-site',bad+'for i in (0 ..< 2) {\n'+site+'}', 'hi\n2\nhi\n2\n',[label(3)+':2',label(3)+':2']],
  ['exit-status',bad+'try { eval $code }\nexit $[_error.code]', 'hi\n',[label(2)+':2'],2],
  ['cross-site',bad+site+site, 'hi\n2\nhi\n2\n',[label(2)+':2',label(4)+':2']],
  ['cross-file',bad+'source ./alpha.ysh\nsource ./beta.ysh\nsource ./alpha.ysh',
    'hi\n2\nhi\n2\nhi\n2\n',['alpha','beta','alpha'].map(name=>label(1,'./'+name+'.ysh')+':2')],
  ['nested',raw`var target = r'echo \r'
var code = u'echo hi\ntry { eval $target }\nwrite -- $[_error.code]'
eval $code
eval $code`, 'hi\n2\nhi\n2\n',[label(2,label(3))+':1',label(2,label(4))+':1']],
  // The baseline lacks dynamic labels for this runtime error. Keep it visible.
  ['runtime',"var code = 'assert [false]'\n"+site+site, '3\n3\n',[label(2)+':1',label(4)+':1']],
];
const cwd=mkdtempSync(join(tmpdir(),'eval-checks-'));
const env={HOME:cwd,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC',ASAN_OPTIONS:'detect_leaks=0'};
try {
  for (const file of ['alpha.ysh','beta.ysh']) writeFileSync(join(cwd,file),site);
  console.log('case\tbinary\tstatus\tresult\td_stderr_vs_base\tstdout_json\tstderr_json');
  for (const [name,source,expected,labels=[],status=0] of cases) {
    let base;
    for (const [i,bin] of bins.entries()) {
      const r=spawnSync(bin,['--norc','-c',source],{cwd,env,input:'',timeout:5000});
      if (r.error || r.signal) throw r.error ?? Error(r.signal);
      if (i===1) base=r.stderr;
      const err=r.stderr.toString();
      const actual=[...err.matchAll(/^(\[ eval arg at line .* \]:\d+)(?::|$)/gm)]
        .map(m=>m[1]).filter(x=>name!=='nested'||x.includes(' of [ eval arg'));
      const runtime=name==='runtime';
      const detail=runtime?"fatal: Expression isn't true":'OILS-ERR-13';
      const known=runtime && i!==0 && err===("ysh-d: "+detail+'\n').repeat(labels.length);
      const equal=i<2 || r.stderr.equals(base);
      const ok=r.status===status && r.stdout.equals(Buffer.from(expected)) && equal &&
        (labels.length ? err.split(detail).length-1===labels.length : !err) &&
        (known || JSON.stringify(actual)===JSON.stringify(labels));
      if (!ok) process.exitCode=1;
      console.log([name,bin,r.status,!ok?'FAIL':known?'runtime-label-missing':'ok',
        i===0?'reference':i===1?'baseline':equal?'identical':'CHANGED',
        JSON.stringify(r.stdout.toString()),JSON.stringify(err)].join('\t'));
    }
  }
} finally { rmSync(cwd,{recursive:true,force:true}); }
