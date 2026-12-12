# How much of an eval can be shared?

Calling the same line of code twice must still observe changed bindings,
syntax options, input and effects. A closure saved during the first call
must keep its own environment. Two files evaluating the same bytes on the
same line must still be distinguishable in an error message.

Grease D copied every string passed to eval and registered it as a new
source. The registry outlives the call so that functions, command values
and diagnostics can refer back to the source. Dropping every source when
eval returns would discard that information.

Reuse the immutable copy and its line index for equal **bytes and rendered
origin** within a single Memory. Origin includes the calling line and source
label, recursively for nested eval. A single argument also avoids the
temporary string from joining it with spaces. Multiple arguments still use
the existing join when the active options allow them. Empty input has no
tokens to share. Each invocation runs the parser and evaluator again.
Nothing here collects unique sources or changes what counts as an origin.

## Where sharing pays

Change the number of different strings in a cycle while keeping 1,000 eval
calls. Each fragment adds a different number to a running total. Check the
answer independently before sampling the live shell at a read barrier. With
8,192 padding bytes, these are the median resident sizes in KiB from eight
launches per cell on a shared x86-64 Linux host.

| Distinct strings | Parent | Skip single-word join | Search last 8 roots | Share by text and origin |
|---:|---:|---:|---:|---:|
| 1 | 31,870 | 29,006 | 5,846 | 5,836 |
| 8 | 31,834 | 28,960 | 5,846 | 5,834 |
| 9 | 31,774 | 28,964 | 29,018 | 5,826 |
| 64 | 31,678 | 29,080 | 29,094 | 14,926 |
| 1,000 | 34,600 | 29,224 | 29,262 | 29,784 |

Searching recent sources has a cutoff. Cycling through nine fragments
evicted each one just before it was needed. The full lookup trades that
cutoff for a table entry per distinct nonempty pair. With entirely unique
fragments, the table used 560 KiB more resident memory than skipping the
join alone. For 20 padding bytes and entirely unique input the increase
was 230 KiB. The table grows with distinct inputs, so this does not bound a
long-lived interactive session. Process memory also reflects allocator and
collector behavior. The measured jumps need not track source bytes linearly.

For one long fragment, median time to the checked answer was 163.4 ms in
the parent, 98.9 ms skipping the join alone, and 82.5 ms with sharing. See
[all sizes and timings](evidence/eval/summary.tsv) and the
[raw rows](evidence/eval/observations.tsv). All times include startup.

## Reproduce

Use the build procedure for the [source experiment](source-cost.md), with
`ba71bdf21181ebc701a896f6b7a677e7374efa12` as parent. Supply actual applet
paths on Linux with Node 20+. The two controls are optional. To reproduce
them apply [the allocation control](evidence/eval/copy.patch) or
[the eight-root control](evidence/eval/recent.patch) separately to that
parent and rebuild. The order of binaries is rotated and reversed.

```text
node benchmarks/grease-design/eval-cost.mjs PARENT COPY RECENT TRIAL > eval.tsv
node benchmarks/grease-design/eval-summary.mjs eval.tsv
node benchmarks/grease-design/eval-checks.mjs COMPILED_YSH PARENT TRIAL
```

The last command checks 13 programs. These include changes to parser options,
saved closures called in reverse order, line and file changes, nested
diagnostics, argument counts, exit status and repeated side effects.
The compiled control was Grease at `5651cf97a1b5042f24f14112a7ade9a1518eb0bc`
with leak detection disabled for that instrumented executable. The observer
compares complete stderr between D builds. The syntax checks independently
require the right call locations even though compiled Grease prints extra
context. The runtime assertion case still lacks a dynamic source label in D.
It is reported as `runtime-label-missing` and kept apart from passing source
location checks.
