// Compare parent with candidate. Two optional controls isolate allocation
// and the effect of looking back only a fixed number of sources.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {observe} from './read-barrier.mjs';

const paths = process.argv.slice(2).map(path => resolve(path));
const count = paths.length, rounds = 8;
if(process.platform!=='linux' || (count!==2 && count!==4))
  throw Error('Linux usage: node eval-cost.mjs BASE [COPY LOOKBACK] INTERN > eval.tsv');
const digest = path => createHash('sha256').update(readFileSync(path)).digest('hex');
const hashes = paths.map(digest);

const labels = count===2 ? ['base','intern'] : ['base','copy','lookback8','intern'];
console.log('role\tsha256\tpadding\tcalls\tcycle\tround\torder\trss_kib\tpeak_kib\tready_ms\tanswer');
const settings = [1,8,9,64,1000].flatMap(k=>[20,8192].map(p=>[k,p]));
const calls = 1000;
for(let r=0;r<rounds;r++){
  for(let j=0;j<settings.length;j++){
    const [cycle,pad] = settings[(j+3*r)%settings.length];
    const code = [
      'var total = 0',
      "var pad = '" + 'x'.repeat(pad) + "'",
      'for i in (0 ..< '+calls+') {',
      '  var j = i % '+cycle,
      '  eval "setvar total += $[j + 1] # $pad"',
      '}',
      'write -- $total',
      'read --raw-line',
      'write -- ok'
    ].join('\n');
    let expected = 0;
    for(let i=0;i<calls;i++) expected+=i%cycle+1;
    for(let slot=0;slot<count;slot++){
      const index = (r+cycle+(r%8>=4?count-1-slot:slot))%count;
      const m = await observe(paths[index],code,expected);
      console.log([labels[index],hashes[index],pad,calls,cycle,r+1,slot+1,...m,expected].join('\t'));
    }
  }
}
assert.deepEqual(paths.map(digest), hashes, 'Executable changed');
