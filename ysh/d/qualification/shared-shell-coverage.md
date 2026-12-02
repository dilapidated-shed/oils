# Shared shell coverage

This inventory traces 48 observed or missing contracts for process execution,
descriptors, signals, scopes and environment, and options. Use the
[coverage table](shared-shell-coverage.tsv) to map each contract to actual
entrypoints, source owners, zero-based case numbers, results, and gaps.
D source paths in the table are relative to `ysh/d/source/yshd`, with
`app.d` in its parent directory.

## Evidence

- Tested source [79e25db](https://github.com/dilapidated-shed/oils/commit/79e25dbf21d14905cc809285819f447097071b53),
  tree `629c6863a33c51948a37c946cccd69afe9e376aa`.
- The exact [merged-branch run](https://github.com/dilapidated-shed/oils/actions/runs/46911264266)
  passed its registered gates. The [retained archive](https://github.com/dilapidated-shed/oils/actions/runs/46911264266/artifacts/15625000041)
  has SHA-256 `0274811f67bd3273a3af28c2b651fb295efb20f78d5ff860f24b68c478c427a0`.
  Local direct probes and the historical replay used its D executable
  `e376652c7b750b9dc4c5c66f790273e31339ca6961238e227081f3d7552d6d88`
  and the reference from the same source tree under CPython 2.7.13 UCS4.
- Hosted cases refer to the archive's TSVs. Short `full/` and `startup-eval/`
  paths are under `qualification/` in the archive. A hosted verdict
  establishes the assertions and mode of its specific case. Some fixtures
  change options, start a different shell, or use a shell-specific allowance.
  A local pair records an additional observation with its specific inputs.
- The reference dispatches from
  [core/shell.py](https://github.com/dilapidated-shed/oils/blob/79e25dbf21d14905cc809285819f447097071b53/core/shell.py)
  into `osh/cmd_eval.py`, `core/executor.py`, and the installed builtins.
  Native D starts in `app.d` and dispatches through `program.d`. The unchanged
  [spec-runner manifest generator](https://github.com/dilapidated-shed/oils/blob/79e25dbf21d14905cc809285819f447097071b53/test/spec-runner.sh#L24-L58)
  lists 135 OSH, 84 YSH and five disabled fixture files at this source.
  Six files carry the interactive tag. Inspect the shell invocation and the
  assertion before assigning a coverage mode.
- Normal YSH exposes `fork`, `forkwait`, typed traps and `read` directly.
  Literal `&` and parenthesized subshells are gated by `no_parse_osh`.
  String-form traps require clearing `simple_trap_builtin`. Cases with those
  spellings belong to their OSH or explicit option-enabled mode. The same
  underlying process or signal contract can be independently reached in
  default YSH. A forced `-i` command or pipe and a real PTY are distinct.

## October 27 selection and replay

The [historical 360-case table](shared-shell-native-2026-10-27.tsv) contains
11 OSH fixtures. `background` and `builtin-process` cover portions of job
execution. `builtin-trap` covers string-form signal handlers. `builtin-vars`
covers assignment builtins and scope. `builtin-meta` and `builtin-type`
cover shared command lookup. `builtin-bracket`, `builtin-printf`, `arith`,
`arith-context` and `arith-dynamic` cover shared predicates, formatting and
arithmetic. Modern descriptor, PTY and option-specific cases are tracked
separately in the coverage table.

| Replay | Strict pass | OK | N-I | FAIL |
|---|---:|---:|---:|---:|
| October D | 291 | 12 | 6 | 51 |
| October reference | 324 | 17 | 6 | 13 |
| December D, `native-osh` label | 315 | 0 | 0 | 45 |
| December D, `osh` allowances | 311 | 13 | 6 | 30 |
| December reference, `osh` label | 320 | 17 | 6 | 17 |

The [case-by-case replay](shared-shell-replay-2026-12-02.tsv) preserves both
D labellings. The unchanged harness can apply different assertions to
`native-osh` and `osh`, so counts across those two labels measure different
contracts. Locale is `C.UTF-8` in both December replays. The local host's
`/tmp` has mode 0755, so both shells fail the sticky-bit expectation in
`builtin-bracket:27`. The host lacks the `Portugal` timezone file and both
shells fail the corresponding `printf` assertions in cases 47–48. The
reference missed the USR1 marker in this replay of `builtin-trap:26`.
Keep that observation separate from the synchronized typed-trap probe.
These 360 cases are a diagnostic replay alongside the 1,119-case inherited
qualification gate.

## Direct Grease probes to retain

| Contract | Direct observation on the tested tree | Focused qualification |
|---|---|---|
| Foreground process group | In a real YSH PTY, Oils puts the foreground external child in its own process group and gives that group the terminal. D leaves the child in the shell's group. `fg %1` also fails after D `fork`. | Read the child's PID, process group, and terminal foreground group. Check terminal ownership at the next prompt and exercise a stopped job. |
| Multi-stage background wait | With `no_parse_osh` cleared, an earlier failing pipeline stage followed by a successful stage gives `wait --all` status 0 in D and 1 in Oils. | Test a non-final stage failing after the final stage completes, and detect child or job-table leaks. |
| Process substitution | Default YSH `cat <(printf abc)` prints `abc` in Oils and exits 3 in D. All nine local OSH cases failed on D and passed on Oils. | Check input and output substitutions, stream bytes, descriptor ownership and reaping. |
| `noclobber` | Both accept `shopt --set noclobber`. The D command overwrites the existing target. Oils rejects the redirect and preserves the original bytes. | Assert failure and exact original target bytes, then separately test `>\|` and special files. |
| Signal delivery while waiting | A typed USR1 trap preserves status 1 and fires once in both engines. D runs it while the external child is blocked. Oils runs it after the child is released. | Assert delivery and status with a parent-controlled pipe. Record handler order separately until the desired timing contract is settled. |
| Scope and option restoration | Default YSH proc locals restore the outer binding. Temporary child environment values unwind. A scoped `errexit` override runs the block's later command and restores exit-on-error outside it. | Preserve the direct YSH pair. Isolate nested environment bindings and parser option boundaries. |

Preliminary source inspection and direct probes leave additional boundaries
visible in the table, including stopped pipelines, named FDs, combined
redirection, `/dev/fd` on here-documents, and pure evaluation. Qualification
changes can adopt these cases with exact expected observations after the
corresponding contract is settled.
