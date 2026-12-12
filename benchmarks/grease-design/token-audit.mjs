// Node 20+. token-audit.mjs COMPILED PARENT_D [CANDIDATE_D] > observations.tsv
// Build the source by adjoining independently labelled UTF-8 fragments.
// Never ask one shell to supply another shell's expected spans. Keep unsupported
// reports separate from inaccuracies inside reports. No programs are evaluated.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {existsSync,mkdtempSync,readFileSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {resolve,join} from 'node:path';
const bins=process.argv.slice(2).map(s=>resolve(s));
assert(bins.length===2||bins.length===3);
const sha=b=>createHash('sha256').update(b).digest('hex');
const digests=()=>bins.map(x=>sha(readFileSync(x)));
const initial=digests();
const cwd=mkdtempSync(join(tmpdir(),'source-tape-'));
const env={PATH:'/usr/bin:/bin',HOME:cwd,TZ:'UTC',LC_ALL:'C.UTF-8'};
function run(bin,s){
 const r=spawnSync(bin,['--norc','--tool','tokens','-c',s],{cwd,env,timeout:5000,input:''});
 if(r.error||r.signal)throw r.error||Error(r.signal);
 assert(!existsSync(join(cwd,'sentinel')),'inspection executed command substitution');
 return r;
}
function decode(repr){
 // Python-style byte repr, no eval. Reject truncated escapes and raw non-ASCII.
 const quote=repr[0], bytes=[];
 assert((quote==="'"||quote==='"')&&repr.at(-1)===quote);
 for(let i=1;i<repr.length-1;i++){
  let ch=repr[i];
  if(ch==='\\'){
   ch=repr[++i];
   if(ch==='x'){
    const pair=repr.slice(i+1,i+3);
    assert(/^[0-9a-fA-F]{2}$/.test(pair));
    bytes.push(parseInt(pair,16));i+=2;continue;
   }
   assert("nrt\\'\"".includes(ch));
   ch=({n:'\n',r:'\r',t:'\t'})[ch]??ch;
  }else assert(ch!==quote&&ch.charCodeAt(0)<128);
  bytes.push(ch.charCodeAt(0));
 }
 return Buffer.from(bytes);
}
function parse(r){
 const rows=r.stdout.toString('latin1').split('\n');
 assert.equal(rows.pop(),'');
 const tape=rows.map((s,i)=>{
  const m=/^\s*(\d+)\s+(\w+)\s+(.+)$/.exec(s);
  assert(m&&Number(m[1])===i,s);
  return [m[2],decode(m[3])];
 });
 assert.equal(r.stderr.toString(),'('+tape.length+' tokens)\n');
 assert.deepEqual(tape.pop(),['Eof_Real',Buffer.alloc(0)]);
 return tape;
}
function index(tape){
 let offset=0;
 const bytes=Buffer.concat(tape.map(([,b])=>b));
 const role=[], spans=new Set();
 for(const [kind,b] of tape){
  assert(!b.includes(0));
  if(!b.length)continue;
  spans.add(offset+'-'+(offset+b.length));
  role.push(...Array(b.length).fill(kind));offset+=b.length;
 }
 return {bytes,role,spans};
}
function score(expected,actual){
 const a=index(expected), b=index(actual);
 const bytes=Number(a.bytes.equals(b.bytes));
 const matching=[...a.spans].filter(x=>b.spans.has(x)).length;
 // Role fidelity is a separate byte-weighted measure. A split can preserve
 // every role. A mislabeled token can preserve every span.
 const roleBytes=a.role.filter((k,i)=>k===b.role[i]&&a.bytes[i]===b.bytes[i]).length;
 return {bytes,got:b.spans.size,matching,spanF1:2*matching/(a.spans.size+b.spans.size),roleBytes,
   roleShare:roleBytes/a.bytes.length,exact:bytes&&matching===a.spans.size&&matching===b.spans.size&&roleBytes===a.bytes.length};
}
const n=s=>['Expr_Name',s], lit=s=>['Lit_Chars',s], ws=(s=' ')=>['WS_Space',s], sp=(s=' ')=>['Ignored_Space',s];
const eq=['Arith_Equal','='], lb=['Op_LBracket','['], rb=['Op_RBracket',']'], lp=['Op_LParen','('], rp=['Op_RParen',')'];
const comma=['Arith_Comma',','], sub=['Left_DollarBracket','$['], nl=['Op_Newline','\n'], slash=['Arith_Slash','/'];
const sq=s=>[['Left_SingleQuote',"'"],lit(s),['Right_SingleQuote',"'"]];
const dq=items=>[['Left_DoubleQuote','"'],...items,['Right_DoubleQuote','"']];
const write=[lit('write'),ws(),lit('--'),ws()], decl=[['KW_Var','var'],ws(),n('q'),sp(),eq,sp()];
const asBytes=items=>items.map(([k,s])=>[k,Buffer.from(s)]);
const value=['Expr_ValuePipe','▷'];
// Negative controls that would survive a simple byte round trip.
const mutation=score(asBytes([n('x'),value,n('g')]),asBytes([n('x'),lit('▷'),n('g')]));
assert(mutation.bytes&&mutation.spanF1===1&&mutation.roleBytes===2&&!mutation.exact);
const split=score(asBytes([lit('abc')]),asBytes([lit('ab'),lit('c')]));
assert(split.bytes&&split.spanF1===0&&split.roleShare===1&&!split.exact);
const tests=[];
function add(group,key,items){
 const source=items.map(x=>x[1]).join('');
 tests.push({group,key,source,expected:asBytes(items)});
}
const call=[n('f'),lp,n('g'),lp,n('x'),rp,rp], pipe=[n('x'),sp(),value,sp(),n('f')];
for(const [label,wrap] of [['decl',body=>[...decl,...body]],['subst',body=>[...write,sub,...body,rb]],
  ['adjacent',body=>[...write,lit('α'),sub,...body,rb,lit('β')]],
  ['double',body=>[...write,...dq([lit('α'),sub,...body,rb,lit('β')])]]]){
 for(const [key,group,body] of [
  ['nested','shared',call],
  ['utf8','shared',[n('f'),lp,...sq('Türk🎼'),rp]],
  ['named','shared',[n('f'),lp,n('k'),eq,n('x'),comma,sp(),n('y'),rp]],
  ['indexed','shared',[n('xs'),lb,['Expr_DecInt','1'],rb]],
  ['arithmetic','shared',[n('a'),['Arith_Star','*'],n('b')]],
  ['spread','shared',[n('f'),lp,['Expr_Ellipsis','...'],n('xs'),rp]],
  ['repeat','shared',[slash,sp(),...sq('ab'),sp(),['Arith_Star','*'],sp(),slash]],
  ['pipe','keys',pipe],
  ['forward','keys',[n('f'),sp(),['Expr_Then','≫'],sp(),n('g')]],
  ['reverse','keys',[n('g'),sp(),['Expr_Compose','∘'],sp(),n('f')]],
  ['multiply','keys',[n('a'),['Expr_Multiply','×'],n('b')]],
  ['spread-key','keys',[n('f'),lp,['Expr_Ellipsis','…'],n('xs'),rp]],
  ['whole','keys',[slash,sp(),['Eggex_InputStart','⟪'],sp(),...sq('x'),sp(),['Eggex_ZeroOrMore','⋆'],sp(),['Eggex_InputEnd','⟫'],sp(),slash]],
  ['line','keys',[slash,sp(),['Eggex_LineStart','⊢'],sp(),...sq('x'),sp(),['Eggex_LineEnd','⊣'],sp(),slash]]
 ])add(group,label+'/'+key,wrap(body));
}
for(const [name,op] of [['plus',['Arith_Plus','+']],['flow',value]]){
 const group=name==='plus'?'spacing':'key-spacing';
 for(const [i,gap] of ['', ' ', '\t', '  \t ', ' '.repeat(63)].entries()){
  const around=gap?[sp(gap)]:[];
  const inner=[n('x'),...around,op,...around,n('f')];
  const de=[['KW_Var','var'],ws('\t'),n('q'),...around,eq,...around,...inner];
  const out=[...write,sub,...inner,rb];
  for(const [where,line] of [['decl',de],['subst',out]]){
   add(group,where+'/'+i,line);
   add(group,where+'/comments/'+i,[ws('  '),['Lit_Pound','#'],['Ignored_Comment',' 👋'],nl,...line,
     ...(where==='decl'?[sp('  '),['Ignored_Comment','# après']]:[ws('  '),['Lit_Pound','#'],['Ignored_Comment',' après']]),nl]);
  }
 }
}
for(const [label,items] of [
 ['tuple',[...decl,n('a'),comma,sp(),n('b')]],
 ['multiline',[...decl,n('f'),lp,nl,sp(),n('x'),comma,sp(),['Ignored_Comment','# ö'],nl,sp(),n('y'),nl,rp,nl]],
 ['continued',[...decl,n('x'),['Ignored_LineCont','\\\n'],sp('  '),['Arith_Plus','+'],sp(),n('y'),nl]],
 ['crlf',[...decl,n('x'),sp('\r'),nl]],
 ['mixed',[...decl,...call,['Op_Semi',';'],ws(),...write,sub,n('q'),rb]],
 ['adjacent-substitutions',[...write,sub,n('x'),rb,sub,n('y'),rb]],
 ['preserve-source',[...decl,...sq('✱ ▷ ∘ ⊢ ⟪ ⋆ 🔭'),nl,...write,sub,n('q'),rb,nl]],
 ['no-execution',[...decl,['Left_DollarParen','$('],lit('touch'),ws(),lit('sentinel'),['Eof_RParen',')']]]
])add('boundary',label,items);
for(const [key,items] of [
 ['literal',[lit('x▷g')]],['glob',[['Lit_PathStar','✱'],lit('.md')]],
 ['escaped',[['Lit_EscapedChar','\\✱']]],['single',sq('✱')],['double',dq([lit('✱')])],
 ['glyphs',sq('× ▷ ∘ ≫ … ⟪ ⟫ ⊢ ⊣ ⋆ ✱')],['unicode',[lit('👨🏻‍🔧')]]
])add('word',key,[...write,...items]);
for(const [i,source] of ['var q =','var q = f(','var q = x ▷','write -- $[','write -- $[f(x)','write -- "$[x ▷ ]"',
 "var q = 'é", "var q = / digit", "var q = x\nwrite -- $[x ▷", "write -- α\nvar q ="].entries())
 tests.push({group:'incomplete',key:'reject/'+i,source,expected:null});
function diagnose(tape,expected){
 const at=expected.findIndex(([k,b],i)=>!tape[i]||tape[i][0]!==k||!tape[i][1].equals(b));
 const i=at<0?expected.length:at;
 const repr=x=>x?x[0]+' '+x[1].toString():'-';
 return i+' expected '+repr(expected[i])+' saw '+repr(tape[i]);
}
let failures=0;
try{
 console.log('group\tcase\tengine\tstatus\tresult\tbytes\texpected_spans\tobserved_spans\tmatching_spans\tspan_f1\tcorrect_role_bytes\trole_share\tbytes_equal\tstdout_cpp\tstderr_cpp\tfirst_difference\tsource\texecutable_sha256');
 for(const {group,key,source,expected} of tests){
  let cpp;
  for(const [i,bin] of bins.entries()){
   const r=run(bin,source);
   if(!i)cpp=r;
   const reject=r.status===2&&!r.stdout.length&&r.stderr.length>0;
   let outcome=reject?(expected?'unsupported':'rejected'):'bad-report',detail='',s;
   if(expected&&r.status===0){
    const tape=parse(r);s=score(expected,tape);
    outcome=s.exact?'exact':s.bytes?'wrong-role-or-span':'byte-loss';
    if(!s.exact)detail=diagnose(tape,expected);
   }
   if(i===2&&!(outcome==='exact'||outcome==='rejected'))failures++;
   if(!expected&&r.status===0)detail='accepted incomplete input';
   console.log([group,key,['compiled','previous','candidate'][i],r.status,outcome,Buffer.byteLength(source),
     expected?.length??'-',s?.got??'-',s?.matching??'-',s?.spanF1.toFixed(6)??'-',s?.roleBytes??'-',s?.roleShare.toFixed(6)??'-',s?.bytes??'-',
     Number(cpp.stdout.equals(r.stdout)),Number(cpp.stderr.equals(r.stderr)),JSON.stringify(detail),JSON.stringify(source),initial[i]].join('\t'));
  }
 }
 assert.deepEqual(initial,digests());
 if(failures)process.exitCode=1;
}finally{rmSync(cwd,{recursive:true,force:true})}
