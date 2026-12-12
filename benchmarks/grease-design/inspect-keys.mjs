// Node 20+. node inspect-keys.mjs COMPILED_YSH PARENT_D TRIAL_D > observations.tsv
// Non-execution and grammar checks. No performance or rendering claims.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {existsSync, mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';
const bins=process.argv.slice(2).map(x=>resolve(x));
assert.equal(bins.length,3,'Expected compiled, parent D and trial D');
const digest=x=>createHash('sha256').update(x).digest('hex');
const hashes=()=>bins.map(b=>digest(readFileSync(b)));
const before=hashes();
const home=mkdtempSync(join(tmpdir(),'grease-inspect-'));
const env={HOME:home,PATH:'/usr/bin:/bin',LC_ALL:'C.UTF-8',TZ:'UTC',ASAN_OPTIONS:'detect_leaks=0'};
const commands={tree:['-n','--ast-format','abbrev-text'],tokens:['--tool','tokens'],fmt:['--tool','fmt']};
const run=(bin,kind,source)=>{
 const r=spawnSync(bin,['--norc',...commands[kind],'-c',source],{cwd:home,env,timeout:5000,input:''});
 if(r.error||r.signal)throw r.error??Error(r.signal);
 assert(!existsSync(join(home,'sentinel')),'Inspection executed a command');
 return r;
};
const ascii=[
 ['repeat',"'ab' *"],['class','digit+'],['flags','digit+ ; reg_newline i'],
 ['alt',"( 'ab' | 'cd' )+"],['capture','<capture digit+ as n: Int>'],
 ['range','[a-z]{2,4}'],['splice','@missing'],['dot','dot'],
 ['start-end',"%start 'x' %end"],['escapes',String.raw` \x7a \y7a \u{7a} `],
 ['ere','dot ; i ; ERE'],['spaces',"'  '"],
];
const formats=[
 ['decl',re=>'var re = '+re],['const',re=>'const re = '+re],
 ['match',re=>'var found = s ~ '+re],['nonmatch',re=>'var found = s !~ '+re],
 ['arg',re=>'var ys = check('+re+')'],['dollar',re=>'write -- $[s ~ '+re+']'],
 ['command',re=>'call check('+re+')'],['case',re=>"case (true) { ((s ~ "+re+")) { echo hit } }"]
];
const keys=[
 ['repeat',"'ab' ⋆",['Eggex_ZeroOrMore "⋆"']],
 ['whole',"⟪ 'a' ⋆ ⟫",['Eggex_InputStart "⟪"','Eggex_ZeroOrMore "⋆"','Eggex_InputEnd "⟫"']],
 ['line',"⊢ digit ⋆ ⊣",['Eggex_LineStart "⊢"','Eggex_ZeroOrMore "⋆"','Eggex_LineEnd "⊣"']],
 ['literal',"'⋆' *",['SQ "⋆"','Arith_Star "*"']]
];
const flow=[
 ['bare','var x = 2▷f',['Expr_ValuePipe "▷"']],
 ['forward','var x = (f≫g)(2)',['Expr_Then "≫"']],
 ['backward','write -- $[(g ∘ f)(2)]',['Expr_Compose "∘"']],
 ['spread','var x = 2 × 3 ▷ f(…ys; …ns)',['Expr_Multiply "×"','Expr_ValuePipe "▷"','Expr_Ellipsis "…"']],
 ['nested','var x = s ▷ check(/ ⟪ dot ⋆ ⟫ /)',['Expr_ValuePipe "▷"','Eggex_InputStart "⟪"','Eggex_ZeroOrMore "⋆"','Eggex_InputEnd "⟫"']],
 ['quoted',"write -- '▷' '≫' '∘'",['SQ "▷"','SQ "≫"','SQ "∘"']],
 ['no-run',"var x = $(touch sentinel) ▷ check(/ digit+ /)",['Expr_ValuePipe "▷"','Eggex','CommandSub']]
];
const tests=[];
for(const [shape,render] of formats){
 for(const [label,body] of ascii)tests.push(['cpp',shape+'/'+label,render('/ '+body+' /'),'tree',['(Eggex']]);
 for(const [label,body,witness] of keys)tests.push(['keys',shape+'/'+label,render('/ '+body+' /'),'tree',witness]);
}
for(const [key,src,witness] of flow)tests.push(['keys',key,src,'tree',witness]);
for(const [key,src] of [...flow,...keys.map(([name,body])=>[name,'var re = / '+body+' /'])])
 tests.push(['identity',key,'  # source\n'+src+' \t\n','fmt',[]]);
for(const [key,src] of [['invalid','var r = / not_a_class /'],['missing','var r = / digit'],['suffix','var r = / dot /\nvar x ='],['pipe','var x = / dot / ▷']])
 for(const kind of ['tree','fmt'])tests.push(['reject',key,src,kind,[]]);
for(const [key,src,token] of [['plain','write -- ✱.txt','Lit_PathStar'],['quoted',"write -- '✱'",'Lit_Chars'],['escape','write -- \\✱','Lit_EscapedChar'],['literal','echo x▷g','Lit_Chars']])
 tests.push(['word',key,src,'tokens',[token]]);
// Former boundary cases now have independent acceptance criteria. The
// leading separator must preserve the branch, even when the reference loses it.
for(const [key,src] of [['decl','var q = f(g(x))'],['expr','write -- $[f(g(x))]']])
 tests.push(['tokens',key,src,'tokens',[]]);
for(const [key,src] of [['flow','var q = x ▷ f'],['subst','write -- $[x ▷ f]']])
 tests.push(['word',key,src,'tokens',['Expr_ValuePipe']]);
for(const [key,src] of [['empty','var re = / /'],['group','var re = / ( ) /'],['empty-flag','var re = / ; i /']])
 tests.push(['reject',key,src,'fmt',[]]);
tests.push(['keys','leading-choice',"var re = / | 'x' /",'tree',['(Eggex','regex:(SQ x)']]);
tests.push(['tuple','tuple','var re = / digit+ /, 3','tree',['rhs:(expr.Tuple','(Eggex','(Const Expr_DecInt']]);
function answer(r,ref,test){
 const [group,,src,kind,need]=test;
 if(group==='reject')return r.status===2&&r.stdout.length===0&&r.stderr.length>0;
 if(r.status!==0)return false;
 if(group==='tokens')return ref.status===0&&r.stdout.equals(ref.stdout)&&r.stderr.equals(ref.stderr);
 if(group==='tuple'&&(r.stdout.includes('Op_LBracket')||!r.stdout.includes('left:...0x')))return false;
 if(group==='word'){
  const glyph=src.includes('▷')?'▷':'✱';
  const data=[...Buffer.from(glyph)].map(b=>'\\x'+b.toString(16)).join('');
  return r.stdout.toString().split('\n').some(line=>line.includes(need[0])&&line.includes(data));
 }
 if(r.stderr.length)return false;
 if(group==='identity')return r.stdout.equals(Buffer.from(src));
 if(!need.every(s=>r.stdout.includes(s)))return false;
 return group!=='cpp'||ref.status===0&&r.stdout.equals(ref.stdout)&&r.stderr.equals(ref.stderr);
}
try{
 console.error('Binary SHA-256 in comparison order',...before);
 console.log('check\tmode\tprobe\treference\tparent\ttrial\ttrial_sha256\tsource');
 for(const t of tests){
  const [group,probe,src,kind]=t;
  const ref=['cpp','tokens','tuple'].includes(group)?run(bins[0],kind,src):null;
  const [a,b]=bins.slice(1).map(bin=>run(bin,kind,src));
  const mark=r=>answer(r,ref,t)?'ok':r.status?'status-'+r.status:'mismatch';
  const target=mark(b);
  if(target!=='ok')process.exitCode=1;
  console.log([group,kind,probe,ref?mark(ref):'-',mark(a),target,digest(b.stdout),JSON.stringify(src)].join('\t'));
 }
 assert.deepEqual(hashes(),before);
}finally{rmSync(home,{recursive:true,force:true})}
