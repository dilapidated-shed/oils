# Grease D on Linux, December 27

The previous D tree was [82379c8](https://github.com/dilapidated-shed/oils/commit/82379c822d3f4d2156f50a2038dd28d40268789d). The comparison uses the same fixture files and the Python implementation from that tree. It uses x86-64 Linux, the workflow's Icky DMD and runtime revisions, and Python 2.7.13 with UCS4 for the reference and harness.

| Suite | Cases | Previous D | Current D | Python | Only Python passed |
| --- | ---: | ---: | ---: | ---: | ---: |
| 135 OSH fixtures | 2,760 | 2,438 | 2,593 | 2,569 | 0 |
| 84 active YSH fixtures | 1,163 | 1,100 | 1,100 | 1,087 | 0 |

OSH counts include shell-specific alternatives. D has 2,501 strict passes, 92 accepted alternatives, 142 failures and 25 cases marked N-I. The previous D tree missed 152 cases accepted by Python. Matching case numbers across all files shows 155 newly accepted D cases and no previously accepted case lost. YSH still has [63 shared failures](active-shared-failures.tsv). Neither suite establishes equivalence on arbitrary programs.

## Repeat the comparison

Build both interpreters with the [workflow](../../../.github/workflows/ysh-d.yml) through the Python reference step. From the repository root run each command separately.

```
python3 ysh/d/qualification/run-inherited-spec.py --require-reference-parity
ysh/d/.build/ysh-d ysh/d/qualification/observe-seven-osh.grease --all
```

The second command discovers the OSH fixtures with the original harness's `--print-table` and obtains every case number with `--list`. Both programs run under the name `osh` so the same alternatives apply. The observer checks row order, completeness, shell names and result codes. It records the individual logs, exits, hashes and paired table in the directory printed at startup. It exits unsuccessfully if Python alone passes any case. Omitting `--all` retains the historical seven-fixture observation.

For a before-and-after comparison, use the same observer from this revision on both builds. Join the tables by fixture and zero-based case, counting `pass` and `ok` results including numbered alternatives. Verify both directions, since newly passing tests can conceal regressions in the total.

## What the checks cover

* Array declarations, indexed arithmetic and append operations preserve the order of expansion and assignment. Aliases, field splitting, here-documents, command parsing, globbing, redirects, trace output and exit status have additional cases.
* The legacy OSH byte escapes follow [EvalCStringToken](../../../osh/word_compile.py) and [Utf8Encode](../../../data_lang/j8.py). A shell byte string can contain invalid UTF-8. Unicode literals and JSON decoding still enforce their own rules.
* Completion can print reusable registrations with `complete -p` and run a named command with `-C` in a child. Prompt text is passed as arguments. The interactive [pipeline test](check-pipeline-stop.py) sends Ctrl-Z, resumes the same external processes with `fg`, checks input delivery and interrupts the group. This does not cover all shell-owned terminal stages or arbitrary trap configurations.
* The paired source checks cover 199 token reports, 123 rewrites and 30 abbreviated syntax trees. They include negative cases. Function redirects with a command after the header and one or two deferred bodies now require byte-identical tokens. Rewriting some mixed and nonconsecutive here-documents remains unsupported. An inspection match does not imply successful execution.

The two comparisons cover the Linux shell. Android builds, source inspection outside the tested forms and the unresolved language proposals in the [YSH audit](semantic-replay.md#language-work-still-open) remain separate.
