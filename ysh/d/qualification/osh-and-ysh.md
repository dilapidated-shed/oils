# Grease D on Linux, December 27

The previous D tree was [82379c8](https://github.com/dilapidated-shed/oils/commit/82379c822d3f4d2156f50a2038dd28d40268789d). The comparison uses the same fixture files and the Python implementation from that tree. It uses x86-64 Linux, the workflow's Icky DMD and runtime revisions, and Python 2.7.13 with UCS4 for the reference and harness.

| Suite | Cases | Previous D | Current D | Python | Only Python passed |
| --- | ---: | ---: | ---: | ---: | ---: |
| 135 OSH fixtures | 2,760 | 2,439 | 2,594 | 2,569 | 0 |
| 84 active YSH fixtures | 1,163 | 1,100 | 1,100 | 1,087 | 0 |

OSH counts include shell-specific alternatives. D has 2,502 strict passes, 92 accepted alternatives, 141 failures and 25 cases marked N-I. The previous D tree missed 152 cases accepted by Python. Matching case numbers across all files shows 155 newly accepted D cases and no previously accepted case lost. YSH still has [63 shared failures](active-shared-failures.tsv). Neither suite establishes equivalence on arbitrary programs.

Python missed the timing-sensitive SIGINT test in `builtin-trap` case 27 during this run. It produced the accepted result in isolation, bringing Python's total to 2,570 if included. D accepted that case in the full run. The Python-only count is zero either way.

## Changes since the December run

The D interpreter now preserves escaped whitespace at the end of the last
field and implements positive read timeouts. The [read fixture](../../../spec/builtin-read.test.sh)
has two incompatible expectations for case 63. Its general assertion requires
three spaces. Its `OK-4 osh` alternative requires one. The harness substitutes
the latter whenever the executable is named `osh`, so fixing this case changes
its labelled result from `ok-4` to `FAIL`. Case 34, a timed read at EOF, moves
from `FAIL` to `pass`.

The observer keeps both raw results in `paired.tsv`. It additionally requires
all 64 strict D read passes using the [shared driver](run-shared-read.py),
extracts the original case with the upstream harness and runs it directly
under the same `osh` name. The output must contain the three spaces exactly,
with zero status and empty stderr. Only then can the summary distinguish that
specific label difference from an unresolved loss. The labelled acceptance
total never counts the three-space result as an `osh` pass.

## Repeat the comparison

Build both interpreters with the [workflow](../../../.github/workflows/ysh-d.yml) through the Python reference step. Ensure GNU awk runs with only PATH in its environment. The timing test invokes it after the harness clears library search paths. From the repository root run each command separately.

```
python3 ysh/d/qualification/run-inherited-spec.py --require-reference-parity
ysh/d/.build/ysh-d ysh/d/qualification/observe-seven-osh.grease --all
```

The second command discovers the OSH fixtures with the original harness's `--print-table` and obtains every case number with `--list`. Both programs run under the name `osh` so the same alternatives apply. The observer checks row order, completeness, shell names and result codes. It records the individual logs, exits, hashes and paired table in the directory printed at startup. It exits unsuccessfully if Python alone passes any case. Omitting `--all` retains the historical seven-fixture observation.

For a before-and-after comparison, use the same observer from this revision on both builds. Join the tables by fixture and zero-based case, counting `pass` and `ok` results including numbered alternatives. Verify both directions, since newly passing tests can conceal regressions in the total.

## What the checks cover

The [resource-limit check](qualify-ulimit.grease) retains the native and reference labels. Case 22 has two mutually exclusive expected outputs. The original harness grades the D shell's builtin write error as a failure under the generic label even when its output matches Python. The check extracts the unchanged case from the harness and checks the D output directly. The builtin must return 1 and the script must continue to status 0. On a second run with the default signal action restored, the same oversized write must terminate with status 153. An external writer must also receive SIGXFSZ. All three paths must stop at 512 bytes.

* Array declarations, indexed arithmetic and append operations preserve the order of expansion and assignment. Aliases, field splitting, here-documents, command parsing, globbing, redirects, trace output and exit status have additional cases.
* The legacy OSH byte escapes follow [EvalCStringToken](../../../osh/word_compile.py) and [Utf8Encode](../../../data_lang/j8.py). A shell byte string can contain invalid UTF-8. Unicode literals and JSON decoding still enforce their own rules.
* Completion can print reusable registrations with `complete -p` and run a named command with `-C` in a child. Prompt text is passed as arguments. The interactive [pipeline test](check-pipeline-stop.py) sends Ctrl-Z, resumes the same external processes with `fg`, checks input delivery and interrupts the group. This does not cover all shell-owned terminal stages or arbitrary trap configurations.
* The paired source checks cover 199 token reports, 123 rewrites and 30 abbreviated syntax trees. They include negative cases. Function redirects with a command after the header and one or two deferred bodies now require byte-identical tokens. Rewriting some mixed and nonconsecutive here-documents remains unsupported. An inspection match does not imply successful execution.

The two comparisons cover the Linux shell. Android builds, source inspection outside the tested forms and the unresolved language proposals in the [YSH audit](semantic-replay.md#language-work-still-open) remain separate.
