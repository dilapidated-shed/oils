# What should an extra comment cost?

Move the same 24 KiB of text from the end of a program to its beginning,
then into a function just before or after its return. The answer printed,
the number of calls and the amount of input stay fixed. When the function
never runs, the shell still has to read and validate it. When it runs 1,000
times, we can see how much work depends on where the reader put a comment.

## Three different costs

* `Memory.sourcePosition` needs the physical line number, byte column,
  original label and line text, including prefixes of copied fragments.
  The parent recounted every preceding LF for every lookup. Each registered
  source now stores a running LF count and last line start at each complete
  512-byte boundary. Lookups scan at most 511 preceding bytes in that root.
  They still search forward to the next LF. The lookup of the containing
  source is still linear in the number of roots. Unregistered strings keep
  the direct scan. Sources with removed spans still map to the original.
* The lexer skips to the next LF after a comment delimiter. Searching for
  this one ASCII byte leaves the newline token and the existing rules for
  quotes, parameter syntax and word boundaries intact.
* Every function call builds a parser. Even a return may trigger checks for
  punctuation elsewhere in the body. Find the last such byte by inspecting
  blocks from the end, with a forward byte search per block and a scalar
  reverse scan in at most one block. This still examines a linear number of
  bytes when the character is absent. No change to lookahead, execution
  order, error handling or the lifetime of function bodies is intended.

The index trades one pass at registration for less work at each subsequent
lookup. On x86-64 its payload is 16 bytes per complete 512 bytes, up to
3.125%, plus a 16-byte slice field per root and allocator overhead. Tiny
sources allocate no marker array. Repeated eval can keep many separate
sources alive. Resident memory includes those copies, parser allocations,
the collector and the allocator. It cannot isolate the cost of the index.

## Reproduction

Run from the repository root on Linux with Node 20 or later. Build the
parent (`acdf9d5537873c3d0e017730b89658dcbebdf860`) and the revision under test
with the same Icky compiler and flags from the ysh-d workflow. Use paths
to the actual executables. The optional compiled control must be named
`ysh` for applet selection. The examples checkout for this run was
[Grease at 27fd829a](https://github.com/dilapidated-shed/grease/tree/27fd829a96711b3aa1aaa6a705eaa6675d7eef4f).
Each output directory must be new.

```text
node benchmarks/grease-design/line-checks.mjs PARENT TRIAL
node benchmarks/grease-design/source-cost.mjs timings 6 parent PARENT trial TRIAL cpp YSH
node benchmarks/grease-design/workloads.mjs workloads PARENT TRIAL GREASE_CHECKOUT 12
node benchmarks/grease-design/memory.mjs PARENT TRIAL 6
```

* The location observer independently checks status, output, and reported
  line numbers at 288 combinations of byte offset, LF density, Unicode,
  indentation and command. It compares complete diagnostics after replacing
  only the errexit PID. D unit tests additionally check every offset of
  several byte arrays, including end of input, derived sources and slices.
* The timing observer takes arbitrary label and executable pairs. It rotates
  and reverses executable order, retains observations and validates the
  arithmetic result each time. For intermediate builds apply only the marker
  hunks in state.d, only lexer.d, or both complete files without program.d.
  Compare the first and last positions of the same punctuation inside a
  comment. In each pair the parser sees the same set of bytes.
* The workload observer alternates execution order and reports both
  marginal medians and the median and median absolute deviation of paired
  differences. It checks file contents, allocation, arguments, JSON lines
  and successful and unsuccessful sensor record processing. The input
  records are constructed. The mapping and reservation checks require a
  filesystem with the corresponding operations.
* The memory observer samples Linux VmRSS and VmHWM after repeated eval,
  keeping the shell alive on a read. It alternates process order and checks
  both the rendezvous and the exit.

All time measurements include starting a process. The workload observer
also includes the time inside external programs. The compiled control uses
a different build and optimizer. Compare changes within one implementation.
There is no elapsed-time threshold for accepting a change on a shared host.

## Observed on one shared x86-64 Linux host

The [timings](evidence/source-cost/medians.tsv) are medians of six runs
for each cell, using the [identified binaries](evidence/source-cost/binaries.tsv).
The [raw observations](evidence/source-cost/observations.tsv) include
the running order, input hashes and answers. The index build used just the
markers. The forward build included the markers and both forward LF searches.
Each row below uses 1,000 calls and 24 KiB of padding. Times are milliseconds.

| Placement | Parent | Index | Lexer only | Forward | Complete change |
|---|---:|---:|---:|---:|---:|
| After program | 58.2 | 58.9 | 59.6 | 58.2 | 59.3 |
| Before definition | 187.2 | 62.8 | 176.1 | 59.7 | 58.3 |
| Before return | 323.8 | 198.9 | 265.6 | 158.5 | 71.7 |
| After return | 214.5 | 146.4 | 227.6 | 150.9 | 62.7 |
| 768 short comment lines before definition | 181.1 | 61.5 | 176.9 | 58.4 | 58.8 |

With just the forward changes, moving the pair of separators from the front
to the back of the unreachable comment changed 160.1 ms to 94.9 ms. With
the reverse search change the two results were 86.3 ms and 78.5 ms. This
distinguishes the cost of looking for punctuation from the lexer reaching
a comment. There is still measurable work per function call.

The [six workloads](evidence/source-cost/summary.tsv) show no consistent
speedup across their [12 pairs](evidence/source-cost/pairs.tsv) per
[workload](evidence/source-cost/inputs.tsv). Argument processing was faster
in seven pairs and successful sensor processing in four. With 8,192 padding
bytes and 1,000 eval calls, median [resident memory](evidence/source-cost/memory.tsv)
rose from 26,068 to 26,508 KiB. At 2,000 calls it changed from 39,804 to
39,762 KiB. These are process measurements in six paired launches per setting.
The main design question is still why repeated eval retains so many sources.
