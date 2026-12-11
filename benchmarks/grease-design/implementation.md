# What the C++ implementation taught us

All line numbers refer to [abf4b74](https://github.com/dilapidated-shed/oils/tree/abf4b741921f5a5fd87708401e4b1883011133fb).
Generated line numbers refer to `_gen/bin/oils_for_unix.mycpp.cc` in the
[exact source archive](https://github.com/dilapidated-shed/oils/actions/runs/48729772292/artifacts/16492759528).
The [translator](../../mycpp/README.md) emits much of the program from typed
Python. [Handwritten adapters](../../cpp/README.md) and runtime containers own
other choices. The [D evaluator](../../ysh/d/README.md) is independent. Edit
the owner of the behavior, never the generated file.

These are recommendations after the port. This benchmark changes neither shell.

## 1. Fix pattern composition before optimizing it

```grease
var edge = / 'a' | 'b' /
write -- $['xxbQ'.startsWith(edge)] $['xxbQ'.trimStart(edge)]
```

Both executables print `true` and `Q`. The [documented operation](../../doc/ref/chap-type-method.md#trimstart)
can remove only a prefix. The correct outputs are `false` and `xxbQ`.

[method_str.py](../../builtin/method_str.py#L78) and generated lines 17910–17925
attach a start or end marker to an already printed expression. [The printer](../../ysh/regex_translate.py#L216)
joins alternatives with a bare bar. [C++](../../cpp/libc.cc#L117) correctly
hands `^a|b` to the extended regular expression engine. Only the first branch
is anchored. [D explicitly keeps this rule](../../ysh/d/source/yshd/eggex.d#L129).
The [slice](../../ysh/d/source/yshd/string_methods.d#L39) then deletes everything
up to the interior match.

* Reversing alternatives transfers the failure to the other letter. Of 84
  ungrouped [edge probes](evidence/affix.tsv), 24 gave a wrong predicate and
  removed unrelated bytes per shell. On affected examples the excess was
  distance to the interior match plus one, reaching 4,097 bytes. The 42
  grouped controls were correct.
* [Splicing](../../doc/ref/chap-expr-lang.md#re-splice) the choice between a
  start marker and a final `z` plus end marker accepted five of ten nonmembers.
  [Grouping the splice](evidence/splice.tsv) reduced that to zero and retained
  both members, `az` and `bz`.
* A literal dollar in `f$x` was accepted as a suffix. Looking for a final
  dollar in the printed pattern confuses an escaped literal with an anchor.
  With `reg_newline`, [the first line of `a\nx`](evidence/suffix.tsv) also
  passed an absolute-end test.

Keep precedence in the pattern tree. Lower an affix operation around the
whole child. Account for synthetic groups when exposing captures, names and
conversions. A suffix search must consider a later genuine suffix after an
interior line match. Test `a\na` as well as `a\nx`. Verify exported expression
text separately for callers that consume the textual form.

## 2. Keep process facts until the caller chooses a policy

The [C++ wait adapter](../../cpp/core.cc#L32) gets the original wait status.
[Process handling](../../core/process.py#L2200) converts a signal into 128 plus
its number. Generated lines 28752–28765 then ask whether that *converted*
integer says a core was dumped. A broken pipe produced `Broken pipe (core dumped)`
here. D [uses the raw status for that diagnostic](../../ysh/d/source/yshd/process.d#L106)
and printed `Broken pipe`. Preserve this improvement.

Both shells reduce a deliberate producer `exit 141` and a real broken pipe
from `yes` feeding `head -c 0` to the same stage status. With `pipefail` and
`sigpipe_status_ok` enabled, the scalar and both stages all read zero. The
[numeric policy is documented](../../doc/ref/chap-option.md#sigpipe_status_ok).
Explicit exits 140 and 142 survived. The [existing test](../../spec/ysh-options.test.sh#L569)
uses a final 141 in the current process, a different path.

There is also a timing difference. Start with suppression on and have the last
stage turn it off. The compiled producer's 141 becomes zero. D reports 141.
Reversing the setting reverses the difference. Compare generated lines 26524
and 28409 with [jobs.d](../../ysh/d/source/yshd/jobs.d#L181) and
[process.d](../../ysh/d/source/yshd/process.d#L576). D consults the current
option after running the final stage. [All statuses](evidence/pipeline.tsv)
retain the effect of the final stage and both option settings.

Snapshot policy at launch. Keep a per-stage result with an exit, a signal,
or a failure to launch, and record the original signal information. Offer the
old integer projection to existing code. A new consumer can accept a genuine
early reader shutdown yet still catch an intentional 141. A single byte cannot
encode every pair of two byte-sized exit statuses. Even a vector of flattened
integers has already discarded the cause.

## 3. Retain the parsed body and its source locations

Generated `CommandEvaluator::_DoForEach` at line 39158 executes an existing
body node, as in [the source evaluator](../../osh/cmd_eval.py#L1549).
[D's loop](../../ysh/d/source/yshd/program.d#L7196) sends body text back
through [a fresh parser](../../ysh/d/source/yshd/program.d#L9956) on every
iteration. Moving a comment with 8,192 padding characters across the loop
boundary keeps source size, number of additions and output constant.

| 1,000 additions, median milliseconds | Outside | Inside |
|---|---:|---:|
| Compiled, 64 padding bytes | 3.97 | 4.23 |
| Compiled, 8,192 | 4.43 | 4.69 |
| D, 64 | 20.31 | 21.95 |
| D, 8,192 | 32.39 | 54.99 |

With zero iterations the large-comment D pair measured 3.16 and 3.43 ms.
The outside comment also costs time in D. Attribute no precise fraction to
reparsing without counters for parser construction, bytes revisited, source
position lookup and allocation. The builds have different optimization settings.

Place an identical bad list access at any of 16 possible sites. The compiled
diagnostic preserves 16 different correct locations. D emits the same 31
bytes at all 16 sites. [The expression error](../../ysh/d/source/yshd/expr.d#L648)
lacks a position and [the reporter](../../ysh/d/source/yshd/source_report.d#L31)
has a generic path for that case. Across these examples stderr alone loses
four bits about location under equal priors. Prior stdout does distinguish
the sites. [Location results](evidence/location.tsv) do not measure comprehension.

Retain the parsed command, a source identity and offsets. Make diagnostics
render that location on demand. Preserve per-iteration bindings, escaping
closures, unselected branches and redirects. For the compatibility grammar,
invalidate only when actual parse inputs such as alias definitions or parser
options change. Test that behavior before sharing a parsed body across calls.

## 4. Replace repeated work where the source explains the cost

* Generated line 18314 calls [the C++ regex adapter](../../cpp/libc.cc#L117)
  inside a split loop. Each call compiles and frees the pattern. [D](../../ysh/d/source/yshd/eggex.d#L148)
  recompiles and rechecks the whole subject for NUL despite the [outer check](../../ysh/d/source/yshd/string_methods.d#L65).
  The subject check alone scans a length-N NUL-free string once per match.
  For 8,192 commas, median D time was 83.75 ms with Eggex and 5.11 ms with a
  literal. With one comma every 64 bytes at the same length it was 4.62 and
  3.07 ms. Compiled dense results were 9.66 and 3.44 ms. Compile once per
  operation and reuse a validated subject and match storage. Preserve offset,
  locale, flags, empty-match errors and captures. A global cache can wait.
* [The C++ read adapter](../../cpp/core.cc#L44) reserves the entire outstanding
  request before reading. [MaybeShrink](../../mycpp/gc_str.h#L109) changes
  logical length. Generated line 21336 repeats the reservation for bytes
  still owed. With 4,096 bytes delivered, increasing the requested limit from
  4 KiB to 1 MiB raised [whole-process allocated bytes](evidence/capacity.tsv)
  from 296,690 to 2,385,670. These are cumulative runtime counters. D's
  [4 KiB scratch buffer](../../ysh/d/source/yshd/io_stream.d#L86) avoids this
  particular reservation. D has no equivalent counter in this run.
* Both shells use single-byte reads for a shared raw line so an external
  command can inherit the remaining input. For 65,536 bytes plus a newline,
  D took 18.54 ms versus 5.42 ms with a known byte count. Both delivered
  the exact tail, including a zero byte. Keep a shared descriptor operation
  and offer a separately owned buffered stream. A buffer invisible to the
  next executable would break the handoff. Also distinguish up-to-N from
  exact-N reads. Both returned status zero for [zero of 16 requested bytes](evidence/short.tsv).

## 5. Decide where stronger guarantees are useful

* [Dictionary erase](../../mycpp/gc_mylib.h#L77) exchanges the last key with
  the deleted key to keep a compact array. Removing the first of 64 keys
  reversed [62 surviving pairs](evidence/erase.tsv). D preserves all pairs,
  paying for a [scan and a new array](../../ysh/d/source/yshd/value.d#L68).
  Keep stable order. Compare a deletion marker plus periodic compaction under
  churn before committing to that more complicated representation.
* [The C++ integer](../../mycpp/gc_mops.h#L15) is signed 64-bit. D parses
  decimal text into a larger integer and emits 2⁶³ exactly, then [rejects its
  own output](../../ysh/d/source/yshd/data_decode.d#L355) via JSON and JSON8.
  Its source literal also fails. Both implementations reject the literal
  −2⁶³ while accepting it through decimal conversion. [Numeric paths](evidence/numbers.tsv)
  distinguish rejection from changed values. Specify one internal domain and
  explicit checked conversions for restricted consumers.
* `time` uses [wall clock and shell CPU](../../cpp/core.cc#L206).
  The [upstream question about children](../../osh/cmd_eval.py#L1737) became
  [a D test excluding waited CPU](../../ysh/d/source/yshd/timing_test.d#L330).
  In one D `forkwait` run, `time` displayed zero CPU while `times` advanced
  1,020 ms for children. [These counters](evidence/accounting.tsv) have
  different scopes and resolution. Use monotonic elapsed time and separate
  shell and job CPU. Charge only children belonging to the job.
* Eight outputs differing by NUL and trailing line feeds became one under
  `$()` and `io.captureStdout`. [All eight survived](evidence/capture.tsv)
  under `io.captureAll` and `read --all`. Offer explicit capture of bytes,
  a single normalized command result or a sequence of framed records. Do
  not infer the user's desired normalization from how the result is printed.
