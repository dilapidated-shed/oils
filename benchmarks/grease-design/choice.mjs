// Node 20+. node choice.mjs COMPILED PREVIOUS_D REVISED_D > choices.tsv
// One row per pattern. Compact totals per binary and spelling go to stderr.
// This is an oracle for literal ASCII alternatives, not arbitrary Eggex.
import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdtempSync,readFileSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {resolve,join} from 'node:path';

const bins=process.argv.slice(2).map(x=>resolve(x));
assert.equal(bins.length,3,'Pass compiled, previous D and revised D');
const hash=x=>createHash('sha256').update(x).digest('hex');
const hashes=bins.map(x=>hash(readFileSync(x)));
function words(alphabet,limit){
 const result=[''];
 for(let n=0;n<limit;n++)for(const word of result.filter(x=>x.length===n))
  for(const letter of alphabet)result.push(word+letter);
 return result;
}
const literals=words('ab',2).slice(1), subjects=words('abx',3);
const patterns=[];
function add(values,separator,layout,direction){
 const body=values.map(v=>"'"+v+"'").join(' '+separator+' ');
 patterns.push({values,separator,layout,direction,source:(layout==='leading'?separator+' ':'')+body});
}
for(const separator of ['|','or']){
 for(const layout of ['plain','leading'])for(const a of literals)for(const b of literals)if(a<b){
  // Both directions of each pair and all six permutations of each triple.
  for(const middle of [[],...literals.filter(x=>x!==a&&x!==b).map(x=>[x])]){
   add([a,...middle,b],separator,layout,'forward');
   add([b,...middle,a],separator,layout,'reverse');
  }
 }
 for(const values of [[''],['','a','aa'],['a','','aa'],['a','aa','']])add(values,separator,'explicit-empty','control');
}
assert.equal(patterns.length,608);
assert.equal(subjects.length,40);

// First byte offset with a literal match, then the longest match at that offset.
// Null and the empty string are different outcomes.
function expected(values,subject){
 for(let i=0;i<=subject.length;i++){
  const hits=values.filter(x=>subject.startsWith(x,i));
  if(hits.length)return [i,hits.reduce((a,b)=>a.length>b.length?a:b)];
 }
 return null;
}
function parse(line,subject){
 if(line==='absent')return null;
 const m=/^(\d+) (\d+) ([ab]*)$/.exec(line);
 assert(m,line);
 const [,start,end,word]=m;
 assert.equal(+end,+start+word.length);
 assert(+start<=subject.length&&subject.startsWith(word,+start));
 return [+start,word];
}
const fields=['subjects','both_present','both_absent','missed','extra','shifted','start_abs_bytes','length_abs_bytes','wrong_span'];
const cwd=mkdtempSync(join(tmpdir(),'grease-choice-'));
function run(bin,program){
 const r=spawnSync(bin,['--norc','-c',program,'probe',...subjects],{cwd,input:'',encoding:'utf8',timeout:20000,
  env:{HOME:cwd,PATH:'/usr/bin:/bin',TZ:'UTC',LC_ALL:'C.UTF-8'}});
 if(r.error||r.signal)throw r.error??Error(r.signal);
 return r;
}
const show=`
for text in (ARGV) {
 var m = text.search(p)
 if (m is null) { write -- absent } else { write -- "$[m.start(0)] $[m.end(0)] $[m.group(0)]" }
}
`;
try{
 console.log(['binary','layout','separator','direction','source','status',...fields,'span_sha256','binary_sha256'].join('\t'));
 console.error(['binary','layout','separator','patterns',...fields].join('\t'));
 for(const [i,bin] of bins.entries()){
  const label=['compiled','previous','candidate'][i],totals=new Map();
  let forward;
  for(let offset=0;offset<patterns.length;offset+=24){
   const batch=patterns.slice(offset,offset+24);
   const program='var p = null\n'+batch.map(x=>'setvar p = / '+x.source+' /'+show).join('');
   const r=run(bin,program);
   assert.equal(r.status,0,r.stderr.slice(0,500));
   assert.equal(r.stderr,'');
   const lines=r.stdout.split('\n');
   assert.equal(lines.pop(),'');
   assert.equal(lines.length,batch.length*subjects.length);
   for(const [j,{layout,separator,source,direction,values}] of batch.entries()){
    const part=lines.slice(j*subjects.length,(j+1)*subjects.length);
    const digest=hash(part.join('\n')+'\n');
    if(direction==='forward')forward=digest;
    if(direction==='reverse')assert.equal(digest,forward,source);
    const counts=Object.fromEntries(fields.map(k=>[k,0]));
    counts.subjects=subjects.length;
    for(const [n,subject] of subjects.entries()){
     const want=expected(values,subject),got=parse(part[n],subject);
     if(!got&&!want)counts.both_absent++;
     else if(!got)counts.missed++;
     else if(!want)counts.extra++;
     else {
      counts.both_present++;
      counts.shifted+=Number(got[0]!==want[0]);
      counts.start_abs_bytes+=Math.abs(got[0]-want[0]);
      counts.length_abs_bytes+=Math.abs(got[1].length-want[1].length);
      counts.wrong_span+=Number(got[0]!==want[0]||got[1]!==want[1]);
     }
    }
    const row=fields.map(k=>counts[k]);
    const group=[label,layout,separator].join('\t');
    const prev=totals.get(group)||Array(fields.length+1).fill(0);
    totals.set(group,[1,...row].map((v,k)=>v+prev[k]));
    console.log([group,direction,source,0,...row,digest,hashes[i]].join('\t'));
    if(i===2||layout!=='leading')assert.equal(counts.missed+counts.extra+counts.wrong_span,0,source);
   }
  }
  for(const [group,row] of totals)console.error([group,...row].join('\t'));
  for(const source of ['', '( )', '; i', '|', 'or', "'a' |", "'a' or", "'a' | | 'b'", "'a' or or 'b'",'<capture as bad>']){
   const r=run(bin,'var p = / '+source+' /\nwrite -- accepted\n');
   assert([0,2].includes(r.status));
   assert.equal(r.stdout,r.status===0?'accepted\n':'');
   if(i===2)assert.equal(r.status,2,source);
   console.log([label,'malformed','-','control',source,r.status,...fields.map(()=>'-'),'-',hashes[i]].join('\t'));
  }
  assert.equal(hash(readFileSync(bin)),hashes[i]);
 }
}finally{rmSync(cwd,{recursive:true,force:true})}
