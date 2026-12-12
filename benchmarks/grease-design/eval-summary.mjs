// Summarize eval-cost.mjs output, KiB at rendezvous, times to observed answer
import fs from 'node:fs';
import assert from 'node:assert/strict';
const rows=fs.readFileSync(process.argv[2],'utf8').trim().split('\n').slice(1).map(r=>r.split('\t'));
const median=v=>{v.sort((a,b)=>a-b); return (v[(v.length-1)>>1]+v[v.length>>1])/2;};
const names=rows.some(r=>r[0]==='copy') ? ['base','copy','lookback8','intern'] : ['base','intern'];
console.log(['padding','cycle',...names.map(x=>x+'_rss_kib'),...names.map(x=>x+'_ms')].join('\t'));
for(const pad of [20,8192]) for(const k of [1,8,9,64,1000]){
  const sub=rows.filter(r=>+r[2]===pad && +r[4]===k);
  const times=names.map(x=>sub.filter(r=>r[0]===x));
  assert(times.every(v=>v.length===8 && new Set(v.map(r=>r[5])).size===8));
  console.log([pad,k,...[7,9].flatMap(c=>times.map(v=>median(v.map(r=>+r[c])).toFixed(c===7?0:1)))].join('\t'));
}
