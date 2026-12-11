# Reproducing and extending the experiment

## What ran on December 11, 2026

The source under test is [abf4b741](https://github.com/dilapidated-shed/oils/commit/abf4b741921f5a5fd87708401e4b1883011133fb).
It has the same tree (`4d2a130aa5799d8d3e30e6266273529bb04e06e1`) as
[integration commit 7b1c8ae](https://github.com/dilapidated-shed/oils/commit/7b1c8ae594de086a190257476097bf56cb1031aa).

* [Generated reference archive](https://github.com/dilapidated-shed/oils/actions/runs/48729772292/artifacts/16492759528),
  ZIP SHA-256 `c6c5a18b5c6ef8384a8dd8bd6c9ffb3a3a3ae9924e1cac8e955a154b1f80c24a`.
  The inner tar has SHA-256 `a23c02c06da2922af79631745a2bfcdf76e28bc6674ed168b71c839ede613792`.
  Checked its generated build stamp, used the archive's configure with
  `--without-readline` and its `_build/oils.sh` defaults, Debian 13 system C++
  14.2, test reference only. The `_bin/cxx-opt-sh/ysh` applet reported the
  full tested revision. No installation.
* [Icky DMD build](https://github.com/dilapidated-shed/oils/actions/runs/48729772280/artifacts/16494765009),
  ZIP SHA-256 `bf0f28df14118c97fc2320d552cd7fef539ae62d2baaafd5f8c48410a00c1cfe`.
  Ran the archived `ysh-d` directly. Verified its digest against the completed
  full receipt. The [integration archive](https://github.com/dilapidated-shed/oils/actions/runs/48799304865/artifacts/16529969108)
  independently contains byte-identical D and paired tables. The latter
  (`52172b5e33876bc42972cdd9630ff69eb82242dfdeb735ab149d2d68bcced506`)
  has 1,087 joint passes, 10 D-only passes, 66 joint failures across 84
  fixtures. That archived comparison uses Python Grease. This study executed
  direct compiled-versus-D probes separately.
* [Executable and observer digests](evidence/environment.tsv) identify the
  Linux x86-64 runs. The [manifest](evidence/manifest.tsv) covers the other
  tables. Check the archived binaries against the original digests before
  reuse. Hosted archives expire. Rebuilds need their own identities.

## Running it

[measure.mjs](measure.mjs) is a separate Node 24 process observer using only
standard modules. Its arguments in order are a **new output directory** and
one or more pairs of **label** and **absolute Grease executable path**. The
sample labels are `compiled` and `D`. Pass the applet symlink itself. Its
basename selects the language. Use the observer's absolute path from any
directory. Use a disposable Linux host with GNU coreutils at the usual
`/bin` and `/usr/bin` paths, C.UTF-8 and writable temporary storage.
No npm packages. The observer is outside the shell and its build.
[publish.grease](publish.grease) is its private fixture for temporary data.

The observer launches programs directly with argument arrays. It supplies
a private working directory, HOME, PATH, locale and timezone. No other
caller environment is forwarded. Selected allocation probes also request
`OILS_GC_STATS`. A timeout, malformed critical observation or failed control
interrupts collection. Require successful exit and a complete manifest.
Successful collection says nothing about whether a language policy is good.

[Raw observations](evidence/observations.tsv) give each `-c` invocation a
sequential ID, its exact source and input digests, status, elapsed microseconds,
stdout length and digest, stdout hex up to 256 bytes and stderr in hex. A dash
marks omitted large stdout or empty stderr. The argument digest covers the
arguments following the fixed `probe` command name, NUL-terminated. The
generator reconstructs the inputs. Publication uses its own handshake and
[table](evidence/publication.tsv). A held descriptor is opened before sending
the verdict. The script uses a single local directory for both names.

[Timing observations](evidence/timings.tsv) include process creation, shell
startup, work, output collection and exit. Seven fresh invocations per cell
alternate shell and method order. Report medians, retain all samples, and
repeat on the intended deployment build before optimizing. For split, compare
full fields outside the timed loop and their count inside it. For handoff,
check the entire prefix, a separator, then the exact tail read by an external
program. Node supplies stdin, with no assumption about its underlying pipe
implementation. CPU accounting uses a separate one-shot comparison of two
shell reports. No syscall tracing, matched-optimization comparison, RSS
measurement or physical phone measurement is claimed.

## Reading the test panel

[basis.mjs](basis.mjs) forwards argv to external `printf` with a terminating
zero for each argument. An explicit zero-argument guard is essential. Without
it `printf` generates a record for a missing value. Other faults discard empty
items, join all arguments, split on a space, line feed or tab, trim, fold case,
or drop the last argument. [Edit counts](evidence/mutants.tsv) use byte-level
Levenshtein distance with unit costs. Each channel groups programs by identical
observation tuples. Pairs in different groups are distinguishable. The suite
enumerator retains one example per nondominated point at each budget.
Budget is the number of inputs, with equal cost and no frequency weighting.
Pairs are equally weighted. Separate evidence is needed for production rates,
severity, simultaneous faults and data-dependent costs.

## Human work remains unmeasured

Test a returning script maintainer, an interactive operator and a batch author
separately. Give each participant matched, previously unseen variants of the
same operations, with order counterbalanced. Do not show a person both answers
to one puzzle. For each variant ask for exact argv, which command runs, which
bytes become public and where a failure occurred. Record time to a correct
prediction, wrong argument boundaries, unanticipated effects, diagnostic
lookups, edits until repair and abandoned tasks. Preserve censored times.
Use executable witnesses for correctness and reserve fresh tasks for transfer.

Vary how far a binding is from its use and whether a value is absent, empty,
singular or plural. Vary whether status normalization is specified locally or
by the caller. Compare paired differences and uncertainty by experience and
task. Neither shorter code nor shorter diagnostics establish readability.
No one participated in such a study here. Interactive completion, PTY job
control, interrupted writes, cross-device renames, concurrent publishers,
durability after power loss, and real migration costs remain open.
