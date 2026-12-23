# Grease D semantic replay, 20 December 2026

On Linux x86-64, [the D implementation](https://github.com/dilapidated-shed/oils/commit/ae22e6393efa5974b8fefac46be517db496fcba5) passes every active case that passes with the Python reference. It still fails 63 active assertions. [Grease's Linux D package](https://github.com/dilapidated-shed/grease/tree/ce560e76df4c4d27febdbd3933120bc5da96f175/host) followed this run. Device qualification remains separate.

| Same 84 fixtures, 1,163 cases | D | Python | Only D passed | Only Python passed | Both failed |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Merge of PR 64](https://github.com/dilapidated-shed/oils/commit/233713a7177c341a5393c1305059b8be722374ba) | 1,098 | 1,087 | 11 | 0 | 65 |
| `ae22e63` | 1,100 | 1,087 | 13 | 0 | 63 |

Both full replays completed with zero timeouts and zero regressions against either protected set of earlier passes. The full driver also reports an overlapping 1,119-case comparison. Do not add the two totals. No fixture, expected result, allowance, checkpoint or acceptance driver changed.

## What changed in the ledger

The [previous audit](https://github.com/dilapidated-shed/oils/blob/233713a7177c341a5393c1305059b8be722374ba/ysh/d/qualification/active-shared-failures.tsv) had 66 rows. `ysh-builtins` case 18 already passed in D at the merge. Of the remaining 65, only `ysh-var-sub` cases 0 and 1 changed grade. D implements two static operations that the Python version lacks.

- `${x|html}` escapes ampersands, angle brackets and both quote characters in text or quoted HTML attributes. It does not infer an escaping policy from the surrounding language.
- `${x %05d}` uses the shell formatter for one static string or integer conversion from `disouxX`. Multiple or dynamic fields, star widths and time conversions are rejected. Format text is never evaluated as shell code.

The [current audit](active-shared-failures.tsv) contains one row per remaining pair of failures, keyed by fixture, zero-based case and shell mode. Compare the captured stdout bytes and outer process status in each full-run log. The harness prints a status difference only when the actual value differs from the case assertion, which defaults to zero. Stderr is excluded from the comparison column but used for diagnosis. Two cases with addresses or PIDs are marked `volatile_stdout`. Of the 63 pairs, 51 have identical stdout and status. Matching failures can still be defects.

| Primary reason for retaining a failure | Cases |
| --- | ---: |
| Placeholder or explicitly disabled test | 14 |
| Empty, stale or inconsistent output or exit expectation | 16 |
| Setup or shell mode prevents the intended check | 14 |
| A behavioral repair is confirmed separately | 6 |
| Proposed or missing functionality | 6 |
| Reference stub or reference defect | 3 |
| Static scope rule, grammar conflict or error ordering | 4 |

### Repairs hidden by the assertions

| Fixture and case | Observation after repair |
| --- | --- |
| `ysh-unicode` 4 | A Unicode literal accepts encoded U+10FFFF and rejects encoded U+110000 with child status 2. The final echo succeeds. The assertion expects empty stdout despite the status lines. Python accepts both. |
| `ysh-blocks` 3 | A forwarded `cd` block prints `i = 42` in its captured caller frame and returns 0. Python fails the lookup. The assertion expects silence. |
| `ysh-introspect` 1 | `bindFrame` returns another Command. The fixture prints both types but expects silence. Separate tests execute the command, observe live updates, preserve module and source information and check that the original closure stays unchanged. |
| `ysh-bugs` 10 | Both report the typed argument at `eval` on line 11. The diagnostic formerly pointed to the nested return. The program copies diagnostics to stdout and expects none. |
| `ysh-user-feedback` 8 | The parameter named `var` now parses. Both reject the second declaration of `tmp` in the same procedure on line 6. The fixture expects success. |
| `ysh-purity` 13 | Ordinary evaluation prints the frame, ID and stream. D stops on pure VM inspection with status 5 and `OILS-ERR-204`. Python exposes the values again. The fixture expects success and silence. |

The [frame tests](../source/yshd/reflection_test.d), [directory tests](../source/yshd/directory_scope_test.d), [lexer tests](../source/yshd/lexer.d) and [pure evaluation tests](../source/yshd/pure_eval_test.d) check behavior directly. Bound methods, call results and spreads cannot yield standard input directly in pure mode. This is a limited restriction. It does not recursively inspect arbitrary containers or revoke a Frame acquired earlier.

`ysh-proc-meta` 1 never exercises the dangerous alias path. It fails on assignment to a builtin as if it were a local. A separate program could previously put an integer into the live shell-function table through a Dict alias and crash the next dispatch. The table now rejects such writes with a type error. Tests call the original function again after attempted mutation. Normal shell definition and removal still work.

### Language work still open

The reference has no implemented contract for typed Hay conditions, `shopt --table`, prototype freezing or automatic `_ESCAPER` behavior. The leading-dot command expansion example stops at `proc` in OSH. The args example cannot resolve `description`. Neither implementation supports container places such as `&d.key`. Treating a successful ordinary call as evidence of bytecode execution would also be wrong.

Adjacent `((` in the tuple comparison conflicts with arithmetic syntax. For pure `echo *.txt`, D rejects glob expansion first and Python rejects the command first. The status ordering remains different. The [ledger](active-shared-failures.tsv) distinguishes these from tests whose program merely echoes TODO.

### Completion control

Rechecking `ysh-completion` 5 changed its diagnosis to fixture setup. Run these commands from the repository root in each OSH. [The fixture helper](../../../testdata/completion/quoting.bash) runs the candidate through `%q` twice. The resulting word begins with a dollar sign and fails the prefix filter. Both implementations include the literal apostrophe candidate when it starts with `c`. The original fixture still prints an extra blank line.

```sh
. testdata/completion/quoting.bash
compgen -W "$(print-comps-q2)"
compexport -c 'q2-argv c'
complete -W "can't cherry checkout" simple
compexport -c 'simple c'
```

## Interactive behavior

After `echo 33`, both implementations in both modes expand `echo "!!"` and print `echo 33`. The [legacy PTY test](../../../spec/stateful/history_expand.py) expects literal exclamation marks. Basic recall succeeds in all four sessions. The quoted case times out waiting for a literal in all four. The [stateful wrapper](../../../test/stateful.sh) already budgets one failure. The [dedicated expansion test](interactive-history-expansion.test.sh) explicitly requires expansion inside double quotes, consistent with [history lexing](../../../frontend/lexer_def.py) and [reference expansion](../../../osh/history.py).

Both shells passed all 29 cases across the three `interactive-history*.test.sh` fixtures. Native OSH passed 13 terminal binding and three interactive cases. The new CLI regression checks expanded history entries, recall and failed lookup. No history expectation or failure budget changed.

## Inspection without execution

The paired checks covered 54 token reports, 76 `ysh-ify` runs and 21 abbreviated syntax trees, including negative cases. Tokens now cover nested parameter operations, splices, nested extended globs, typed and lazy arguments, command closures, blocks and selected branches and loops. Binary XOR in `2^(3)` remains distinct from a closure prefix.

The follow-up covers the previously rejected procedure, function and `for` headers, OSH arithmetic subscripts, slices and nested defaults in expandable here-documents. It handles traditional shell functions and shell `case` arms, including fall-through and retest terminators. It also preserves backtick escapes during lossless command inspection, including in YSH. Execution keeps its own restrictions. The Python OSH parser rejects `cmd { echo hi; }` at the closing brace. D also rejects it, with an earlier diagnostic.

The expanded checks exercise 135 paired token cases and 92 paired rewrites. They cover word arrays, multiline commands and expression, word and Eggex patterns in YSH `case` arms. The former refusal examples for nested defaults, environment prefixes and adjacent here-documents now require the reference output byte for byte. The Python rewriter can move quotes before an assignment name and repeat the first body of a multiple here-document. These outputs are compatibility results. Review rewritten programs before running them.

Compare complete scripts by running each interpreter with `--tool tokens` on standard input and saving exit status, stdout and stderr separately. Compare accepted and rejected inputs separately. A file can have an exact token report and still fail during execution. For instance, the execution tests also check that a command like `xargs -I {}` gets its literal replacement argument.

Unsupported controls still require status 2, empty stdout and no file effects. Token reports still reject shell array initializers (including `declare -a`) and OSH double brackets inside parameter defaults. Rewriting still rejects an ordinary redirect following a here-document. Arithmetic `for ((…))` headers and some malformed-input diagnostics remain outside token parity.

### Places and command operators, 23 December 2026

The next replay expands the checks to 156 paired token cases and 28 abbreviated trees. It checks the location of a stray closing parenthesis inside a command list and both bytes of the retired `..` range operator. A closing `]` outside an expression or bracket argument can be an ordinary word. The expression parser still owns the closing bracket in `$[len([1])]`.

An ordinary Place retains its name and blame token in the tree. The reference rejects field and index destinations such as `&d.key` and `&xs[0]` at the trailer. Those cases still expect a parse error. The [execution regression](../source/yshd/invocation_order_test.d) checks that `call &out->setValue(42)` sets the variable, bitwise operations stay inside the expression and `call 3 > limit` cannot create a file named `limit`.

## Additional OSH results

The [seven-fixture observer](observe-seven-osh.grease) uses the original harness twice with basename `osh`. This makes the OSH-specific alternatives apply equally. It preserves individual harness exits, both logs per fixture and one paired table. Its completion only verifies data collection.

| Fixture | D at PR 64 | D now | Python |
| --- | ---: | ---: | ---: |
| builtin-bind | 9 | 9 | 9 |
| builtin-fc | 14 | 14 | 12 |
| builtin-kill | 18 | 20 | 18 |
| interactive | 18 | 18 | 18 |
| array | 76 | 76 | 76 |
| vars-special | 39 | 41 | 39 |
| sh-options-bash | 7 | 7 | 7 |
| **Accepted of 190** | **181** | **185** | **179** |

Each total includes three explicit `ok` alternatives. The D result is 182 strict passes and three alternatives. The four new passes are `builtin-kill` 9 and 15, and `vars-special` 6 and 28. Invalid listing operands no longer discard valid signal translations. A missing job gives `wait` status 127. Inherited variables cannot spoof the startup process IDs. Arithmetic loop updates and conditions see the header line again.

Of the five remaining failures, `vars-special` 17 exits 99 on a path ending in `/osh` before testing RANDOM. `array` 67 and 68 require arithmetic operands for `-v`. `sh-options-bash` 2 asks for unimplemented BASHOPTS. Case 7 now tracks xtrace correctly through both `shopt` and `set`, but the expected output omits the existing hashall default.

The separate 64-case `builtin-read` checkpoint also passed its regression gate. Both implementations have 62 strict passes. Positive `read -t` remains unsupported. Case 63 has identical output, with only the reference label receiving an `ok-4` alternative.

## Reproduction

Start from an Oils checkout named `oils` under `/home`. Some fixtures check these path components. Use the [pinned build recipe](../../../.github/workflows/ysh-d.yml) through the minimal Python reference build. The local host was Debian 13 x86-64. The test-only UCS4 Python 2.7.13 build required renaming its internal `sinpi` helper in `Modules/mathmodule.c` to avoid a glibc declaration collision. Neither the shell reference nor the fixtures were patched. The hosted job uses Ubuntu 24.04.

Run from the repository root with Python 2.7 on PATH and a fresh output path for the full driver. Use the observer from this revision for the supplementary comparison.

```sh
ysh/d/.build/ysh-d-unittests
ysh/d/.build/ysh-d-cli-unittests -c true
python3 ysh/d/qualification/run-inherited-spec.py --require-reference-parity --output-dir /home/agent/observed-full
python3 ysh/d/qualification/run-shared-read.py
python3 ysh/d/qualification/check-source-tokens.py ysh/d/.build/ysh-d
python3 ysh/d/qualification/check-ysh-rewrite.py ysh/d/.build/ysh-d
ysh/d/.build/ysh-d ysh/d/qualification/qualify-source-trees.grease
ysh/d/.build/ysh-d ysh/d/qualification/observe-seven-osh.grease
```

The two unit runs passed 85 library and 86 CLI modules. Focused runs of `run-inherited-spec.py` passed `--observe smoke` (24), `--observe completion`, `--focused compgen` (148), `--focused word-eval` (940), `--focused startup-eval` (274), `--focused wait-all` (10) and `--focused environment-object` (8). These overlap other checks.

For the terminal discrepancy, make a symlink named `osh-d` to the absolute D executable. With `pexpect` and `pyte` installed, use the following independent run. It intentionally reports the four quoted-case failures.

```sh
env -u PS1 TERM=dumb INPUTRC=/dev/null HISTFILE= YSH_HISTFILE= PYTHONPATH=. python3 spec/stateful/history_expand.py --num-retries 0 --pexpect-timeout 2 --verbose "$PWD/ysh/d/.build/ysh-d" "$PWD/bin/ysh" "$PWD/osh-d" "$PWD/bin/osh"
```

Verify `receipt.tsv` in each full run for scope `full`, completion, revision, clean tracked diff and hashes. Compare `active-ysh-paired.tsv` by key. The only two changed lines are the interpolation cases. To check the audit inventory, select the doubly failing rows and compare all three key columns in order.

```sh
grep '	FAIL	FAIL$' /home/agent/observed-full/active-ysh-paired.tsv | cut -f1-3 > /home/agent/observed-full/failing-keys
tail -n +2 ysh/d/qualification/active-shared-failures.tsv | cut -f1-3 | diff -u /home/agent/observed-full/failing-keys -
```

| Local evidence | SHA-256 |
| --- | --- |
| Active table at `233713a` | `7bd9e21151c791689d06823e797e8df61cee0c5d3b9462c2044ac8601f4d4b97` |
| Active table at `ae22e63` | `2adc8e125248abf566717268cca842d73d0ecafec7bd51fcef1993673a554059` |
| Seven-fixture paired table | `9a1059f39db4ae151b8315658ccde74b64e9da01c63d8fd07c19f8a4fc510a3f` |
| Local `ysh-d` at `ae22e63` | `23cf83741fbb5eb7cba708c37bfa8c65932388642b5487d801cce265d8477055` |

The audit and observation script follow the implementation commit. Rebuilding in a different directory or on another host may change the executable digest.

## Delivery through Grease

[Grease at c2b7e91](https://github.com/dilapidated-shed/grease/tree/c2b7e91fa8ef9f536c9af65f5c2a1b17cccb79b9) records Oils `5651cf97a1b5042f24f14112a7ade9a1518eb0bc` in the `source` gitlink. The `.gitmodules` branch hint is `grease/main`. Its tip `dd39aa720c386f9ad007fb96f6475c6afbce297c` has the same tree as the pin. The [merge of PR 64](https://github.com/dilapidated-shed/oils/commit/233713a7177c341a5393c1305059b8be722374ba) on `d/ysh-first-slice` descends from both. Repointing the gitlink alone would still select the existing reference builds.

1. **Qualify the candidate.** Oils `.github/workflows/ysh-d.yml` uses Icky DMD `ccf61ab82659b9eadee2d05b489fb195956cef88`, druntime `74917954b53f7f35b13e61b4438c7253834929ed` and Phobos `7b158eba80b97dfcdd8931bcaea1ad0ca35ceb95`. The Linux x86-64 job can upload partial artifacts even on failure. Check its conclusion, the exact source SHA and the executable and table digests in `qualification/full/receipt.tsv`. Its dynamic C++ dependency check alone cannot establish the entire static and transitive closure. [Managed eligibility](https://github.com/isomorphisms/ai-ci/blob/55841e46537eb99310d11316761b6f685f1eaa62/docs/build-campaign-01/wave2/BC-CF08/jobs/BC-CF08-S01.md) excludes C++ and distinguishes partial D from a complete runtime.
2. **Bind the package.** Review a separate Grease gitlink update to reachable, tested Oils source. Verify the checked-out submodule SHA against `HEAD:source`. Add a D job or consume the exact successful Oils artifact, bind its digest to both source and packaging revisions, and run the existing Grease examples with the actual D executable. Keep the existing `.github/workflows/grease-receipt.yml` C++ oracle separate. Its push filter currently names `main`, while Grease's default branch is `grease`.
3. **Wire the host build.** At [Cat Food cfdf5c3](https://github.com/isomorphisms/catfood/tree/cfdf5c331cc108a05b6b22ae0be9dc120a0a9a96), `bootstrap.sh` requests the absent Grease branch `main`. Resolve `grease` for fresh and existing single-branch clones. `CATFOOD_YSH` can select a candidate for the updater, but `build-tools.sh` still builds a Python 2 launcher in `build_grease`. Add an explicit D build or verified acquisition path with source, toolchain and package identities in the build stamp. Run the installed-command and consumer checks before activation. The separate Oils row in `tools.tsv` does not control this build.
4. **Qualify each target separately.** Grease's `phone-armv7-runtime.yml` and `tablet-aarch64-runtime.yml` generate C++ with `cpp-tarball`. Android needs D builds for the actual Bionic ABIs (armeabi-v7a and arm64-v8a, API 28), verified runtime dependencies, and tested entry modes. Cat Food checks `bin/ysh`, `bin/grease` and `receipts/build.tsv` against `android/packages.tsv` and `android/grease-payloads.tsv` via `android/verify-grease-package.sh`. Qualify package installation and execution on each target before reporting device acceptance. `followers/host-cells.tsv` separately records SDF NetBSD 9.3 amd64/Xeon X5460, where the full runtime is still missing.

### Consumer tests on the local D binary

Using the [Grease receipt inputs](https://github.com/dilapidated-shed/grease/blob/c2b7e91fa8ef9f536c9af65f5c2a1b17cccb79b9/.github/workflows/grease-receipt.yml) with the D binary above, `fallocate-keep-size.ysh` increased allocated blocks from 0 to 2,048 on a new empty file without changing its length. In a 4,096-byte file starting with `fragment`, `ib-mapped-index.ysh` persisted `pensieve` and retained all remaining bytes. `accelerometer-inspection.ysh` accepted the C fixture from [the pinned producer](https://github.com/Ashtray-Archer/utilities-android-phone-user/blob/c8e148889645113040f243d5d3c6801274eae3f1/accelerometer/tests/inspection_fixture.c). Removing only the `compact.encode_status` row produced exit 5. All three examples used the D executable directly.

### Staged Cat Food command

Parsing only `update-tools.ysh` missed a failure in its sourced helper `ci/repositories.sh`. In a function body the syntax pass mistook the leading `[` of a test command for a lazy argument list. Parsing the definition now succeeds. Executing that command under YSH's `simple_test_builtin` still returns 2 as in Python, while OSH runs the test. Lazy arguments following a command name still use expression syntax.

With a local Cat Food checkout containing the commit cited above, run the [offline check](qualify-catfood-links.grease) from the Oils root.

```sh
ysh/d/.build/ysh-d ysh/d/qualification/qualify-catfood-links.grease /path/to/catfood
```

The check exports the pinned Cat Food tree to a private directory, stages D at `.build/grease/bin/grease` in an empty workbench and runs the unmodified updater with its production manifest in links-only mode. The first and repeat passes both validated the manifest, linked `bin/grease` to the staged executable and printed `grease=42` through that link. This tests the last host installation step. It bypasses fetching, building and stamping. It does not qualify a full bootstrap, change the source pin or alter a user's installation.
