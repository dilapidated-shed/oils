// Run from Oils root. node quote-probe.mjs COMPILED_YSH D_YSH [OTHER_D_YSH ...]
// TSV to stdout. Exit 1 on any mismatch, including a failed control.
import {spawnSync} from 'node:child_process';
import {mkdtempSync, readFileSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
const bins = process.argv.slice(2);
if (bins.length < 2) throw Error('expected compiled ysh, then at least one D binary');
const home = mkdtempSync(join(tmpdir(),'quote-case-'));
const env = {HOME:home, PATH:'/usr/bin:/bin', TZ:'UTC', LC_ALL:'C.UTF-8', ASAN_OPTIONS:'detect_leaks=0'};
const raw = String.raw;
const file = 'stdlib/ysh/quote.ysh';
const src = readFileSync(file,'utf8');
// Input, sh, make, ninja. Based on stdlib/ysh/quote-test.ysh:9-55.
const rows = [
  ['dir/my-file.txt',"'dir/my-file.txt'",'dir/my-file.txt','dir/my-file.txt'],
  ['', "''", '', ''], ["'", "''\\'''", "'", "'"], ['$',"'$'",'$$','$$'],
  ['%',"'%'",'\\%','%'], ['\\',"'\\'",'\\\\','\\'], ['[',"'['",'\\[','['],
  [']',"']'",'\\]',']'], ['*',"'*'",'\\*','*'], ['?',"'?'",'\\?','?'],
  [' ',"' '",' ','$ '], [':',"':'",':','$:']
];
const output = rows.map(row=>row.slice(1).join('\n')+'\n').join('')+'10\n10\n10\n10\n';
function load(path, pick=false) {
  const prefix = pick ? '' : 'quote.';
  const program = 'use '+path+(pick?' --pick sh make ninja':'')+'\n'+
    'for x in (ARGV) { write -- $['+prefix+'sh(x)] $['+prefix+'make(x)] $['+prefix+'ninja(x)] }\n'+
    ['make','ninja'].flatMap(f=>['r','n'].map(c=>
      "try { call "+prefix+f+"(u'\\"+c+"') }\nwrite -- $[_error.code]\n")).join('');
  return ['-c',program,'quote-probe',...rows.map(row=>row[0])];
}
const run = (bin,args) => {
  const r = spawnSync(bin,['--norc',...args],{env,input:'',timeout:5000,encoding:'utf8'});
  if (r.error || r.signal) throw r.error ?? Error(r.signal);
  return r;
};
const arm = raw`case (u'\r') { (\r) | (\n) { echo match } (else) { echo miss } }`;
const body = raw`(\r) { echo match } (else) { echo miss } }`;
const first = raw`case (u'\r') { ('x') { echo skip }`;
const options = ['-c','shopt -p'];
try {
  const scratch = join(home,'quote.ysh');
  writeFileSync(scratch,src.replaceAll(/\((\\[rn])\)/g,"(u'$1')"));
  const defaults = run(bins[0],options).stdout;
  const probes = [
    ['options',options,defaults],
    ['active',['-c','write -- $LIB_YSH\nshopt -p no_parse_backslash parse_paren parse_ysh_string'],
      '///ysh\nshopt -s no_parse_backslash\nshopt -s parse_paren\nshopt -s parse_ysh_string\n'],
    ['subject',['-c',raw`case (\r) { (u'\r') { echo match } }`],'match\n'],
    ['arm',['-c',arm],'match\n'],
    ['arm-literal',['-c',"case ('r') { "+body],'miss\n'],
    ['arm-pipe',['-c',raw`case (u'\r') { ('x') | `+body],'match\n'],
    ['arm-inline',['-c',first+' '+body],'match\n'],
    ['arm-newline',['-c',first+'\n'+body],'match\n'],
    ['arm-byte',['-c',raw`case ('z') { (\y7a) { echo match } }`],'match\n'],
    ['arm-unicode',['-c',raw`case ('z') { (\u{7a}) { echo match } }`],'match\n'],
    ['bad-arm',['-c',raw`case ('q') { (\q) { echo invalid } }`],'',2],
    ['bad-shell',['-c',raw`case (u'\r') { (u'\r') { echo \r } }`],'',2],
    ['parse-only',['-n','--ast-format','none',file],''],
    ['local-pick',load(file,true),output],
    ['resource',load('///ysh/quote.ysh'),output],
    ['library',load('$LIB_YSH/quote.ysh'),output],
    ['relaxed',['+O','no_parse_backslash',...load(file)],output],
    ['quoted-copy',load(scratch),output],
  ];
  console.log('probe\tbinary\texpected\tstatus\tresult\tdetail');
  for (const [name,args,out,status=0] of probes) for (const bin of bins) {
    const r=run(bin,args);
    const errOK=status===2 ? !!r.stderr : !r.stderr || (args[0]==='-n' && r.stderr==='AST not printed.\n');
    const ok=r.status===status && out===r.stdout && errOK;
    if (!ok) process.exitCode=1;
    const why=r.stderr.trimEnd().split('\n').at(-1) || (out===r.stdout?'':'unexpected stdout: '+JSON.stringify(r.stdout));
    console.log([name,bin,status,r.status,ok?'ok':'FAIL',why].join('\t'));
  }
} finally { rmSync(home,{recursive:true,force:true}); }
