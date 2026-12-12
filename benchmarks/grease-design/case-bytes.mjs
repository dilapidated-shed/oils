// Usage: node case-bytes.mjs COMPILED_YSH ORIGINAL_D TRIAL_D
import {spawnSync} from 'node:child_process';
import {resolve} from 'node:path';
const bins=process.argv.slice(2).map(b=>resolve(b));
if(bins.length!==3) throw Error('compiled, baseline and trial paths required');
const env={PATH:'/usr/bin:/bin',TZ:'UTC',HOME:'/nonexistent',LC_ALL:'C.UTF-8',ASAN_OPTIONS:'detect_leaks=0'};
const samples=[
  ['high','write -- $[\\U{110000}]',2,''],
  ['surrogate','write -- $[\\U{D800}]',2,''],
  ['valid','write -- $[\\U{10ffff}]',0,'f48fbfbf0a'],
];
for(const c of ['U{0}','u{0}','x00','y00']){
  samples.push(['NUL-'+c,"write -- $['z' ~ / \\"+c+" /]",3,'']);
  samples.push(['class-NUL-'+c,"write -- $['z' ~ / [\\"+c+"] /]",1,'']);
}
for(const k of ['q','U','b','/','0','x7a','*']){
  samples.push(['bare-'+k,'write -- $[\\'+k+']',2,'']);
  samples.push(['nested-'+k,'case (1) { (len("$[\\'+k+']")) { echo hit } }',2,'']);
}
console.log('meaning\twanted\tcompiled\toriginal\ttrial\tprogram');
for(const [name,src,status,hex] of samples){
  const target=status+'/'+hex;
  const results=bins.map(bin=>{
    const v=spawnSync(bin,['--norc','-c',src],{env,input:'',timeout:5000});
    if(v.error||v.signal)throw v.error??Error(v.signal);
    return v.status+'/'+v.stdout.toString('hex');
  });
  if(results[2]!==target)process.exitCode=1;
  console.log([name,target,...results,JSON.stringify(src)].join('\t'));
}
