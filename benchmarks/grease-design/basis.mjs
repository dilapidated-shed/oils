// Behavioral mutants of a Grease argv forwarder, NOT compiler mutants.
// Hold the reader fixed. Observe external printf's NUL-terminated records.
import assert from 'node:assert/strict';

const printf = "/usr/bin/printf '%s\\0' ";
const each = value => 'for s in (ARGV) { '+printf+value+' }';
const controls = {
  identity: 'if (len(ARGV) > 0) { '+printf+'@ARGV }',
  synthesizeEmpty: printf+'@ARGV',
  dropEmpty: "for s in (ARGV) { if (s !== '') { "+printf+'"$s" } }',
  join: "if (len(ARGV) > 0) { "+printf+"\"$[join(ARGV, ' ')]\" }",
  splitSpace: each("@[s.split(' ')]"),
  splitLine: each("@[s.split(b'\\n')]"),
  trim: each('$[s.trim()]'),
  fold: each('$[s.lower()]'),
  dropLast: 'if (len(ARGV) > 1) { '+printf+'@[ARGV[0:-1]] }',
  splitTab: each("@[s.split(b'\\t')]"),
};
const cases = {
  zero:[], empty:[''], word:['ax'], pair:['ax','by'], blank:['a b'],
  edge:[' a '], newline:['a\nb'], capitals:['Ax'], tail:['ax',''],
  mixed:['-n','a b','a\nb','',' X '], literal:['*','-n','?','é'],
  duplicate:['ax','ax'], tab:['a\tb']
};

function edits(a,b) {
  let row = Array.from({length:b.length+1},(_,i)=>i);
  for (const x of a) {
    const next = [row[0]+1];
    for (let j=0;j<b.length;j++) {
      next.push(Math.min(next[j]+1,row[j+1]+1,row[j]+Number(x!==b[j])));
    }
    row = next;
  }
  return row[b.length];
}

// Exhaust all subsets of this small panel. A suite can detect every fault
// without separating them. Keep the healthy control in the partition.
function characterize(rows) {
  const names = Object.keys(rows);
  const width = rows[names[0]].length;
  assert(names.length <= 18);
  function observe(mask) {
    const selected = names.filter((_,i)=>mask & (1<<i));
    const groups = new Map();
    for (let col=0;col<width;col++) {
      const signature = selected.map(r=>rows[r][col]).join(',');
      groups.set(signature,(groups.get(signature)||0)+1);
    }
    let pairs=width*(width-1)/2;
    for (const n of groups.values()) pairs -= n*(n-1)/2;
    const control = selected.map(r=>rows[r][0]).join(',');
    return {selected, detected:width-groups.get(control), pairs};
  }
  const all = (1<<names.length)-1;
  const full = observe(all);
  const best = {detected:full, pairs:full};
  const budgets = names.map(()=>new Map());
  for (let m=1;m<=all;m++) {
    const item = observe(m);
    const budget = budgets[item.selected.length-1];
    if (!budget.has(item.detected) || budget.get(item.detected).pairs < item.pairs)
      budget.set(item.detected,item);
    for (const goal of ['detected','pairs']) {
      if (item[goal]===full[goal] && item.selected.length<best[goal].selected.length)
        best[goal] = item;
    }
  }
  const frontier = budgets.flatMap(budget=>{
    const items = [...budget.values()];
    return items.filter(a=>!items.some(b=>b.detected>a.detected && b.pairs>=a.pairs));
  });
  return {full,best,frontier};
}

export function measureBasis(shell,run,record) {
  assert.equal(edits(Buffer.from('a\0b'),Buffer.from('a b')),1);
  assert.equal(edits(Buffer.alloc(0),Buffer.from('é')),2);
  const check = characterize({both:[0,1,1],onlyA:[0,1,0],again:[0,1,1]});
  assert.equal(check.best.detected.selected.length,1);
  assert.equal(check.best.pairs.selected.length,2);
  assert.equal(check.full.pairs,3);
  const channels = {different:{}, edits:{}, bytes:{}};
  for (const [name,args] of Object.entries(cases)) {
    const expected = Buffer.from(args.map(x=>x+'\0').join(''));
    for (const rows of Object.values(channels)) rows[name] = [];
    for (const [variant,source] of Object.entries(controls)) {
      const {id,out} = run(shell,'argv',name+'-'+variant,source,{args});
      const distance = edits(expected,out);
      if (variant==='identity') assert.equal(distance,0,'failed identity '+name);
      record('mutants',{shell,id,name,variant,expected_bytes:expected.length,byte_edits:distance});
      channels.different[name].push(Number(distance>0));
      channels.edits[name].push(distance);
      channels.bytes[name].push(out.toString('hex'));
    }
  }
  const bad = Object.keys(controls).slice(1);
  for (const [panel,inputs] of [['before-tab',Object.keys(cases).slice(0,-1)],['expanded',Object.keys(cases)]]) {
    const missed = bad.filter((_,i)=>inputs.every(k=>!channels.different[k][i+1]));
    if (panel==='before-tab') assert.deepEqual(missed,['splitTab']);
    else assert.deepEqual(missed,[]);
    for (const [channel,rows] of Object.entries(channels)) {
      const {full,best,frontier} = characterize(Object.fromEntries(inputs.map(k=>[k,rows[k]])));
      for (const point of frontier)
        record('frontier',{shell,panel,channel,budget:point.selected.length,detected:point.detected,
          separated:point.pairs,example:point.selected.join(',')});
      for (const [objective,suite] of Object.entries(best)) {
        record('basis',{shell,panel,channel,objective,available:inputs.length,mutants:bad.length,
          pairs:bad.length*(bad.length+1)/2,missed:missed.join(',')||'-',
          max_detected:full.detected,max_separated:full.pairs,
          subset:suite.selected.join(','),detected:suite.detected,separated:suite.pairs});
      }
    }
  }
}
