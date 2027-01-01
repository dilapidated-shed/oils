# YSH in D

See [Trying Grease with a programmer’s keyboard](semantic-keys.md) for
the experimental operators, intentional pattern fixes and independent tests.
Try [editing a command](command-fields.md) with `grease --edit`. The
prototype reads Grease D source, selects whole fields and explains declared
options without running the buffer.

This directory is an independent D translation of YSH. The translation target is the language and its tests, not the generated C++ emitted by `mycpp`.

On Linux the D interpreter can resume a stopped job with `bg`, suggest
live jobs with `compgen -j`, list signals and complete GNU Readline
function names. The [terminal replay](qualification/check-pipeline-stop.py)
checks that a resumed background pipeline leaves the shell in control
of the terminal and that `wait $!` returns the last stage's status.

`use ///ysh/math.ysh --all-provided` imports the names in `__provide__`.
The module keeps its private helpers and its cached identity. Adding a
property to the module after loading it cannot extend the export list.
`--all-for-testing` is still a stub. For memory diagnostics, `pp gc-stats_`
writes the D collector's used and free bytes, cumulative thread allocations
and collection count to stderr without forcing a collection. The collector
can update heap sizes at collection time.

The [rewrite comparisons](qualification/check-ysh-rewrite.py) now exercise
here-documents across pipelines, boolean lists, background jobs and
semicolon-separated commands. Some combinations with negation and compound
conditionals still differ from the reference printer.

The [December 27 comparison](qualification/osh-and-ysh.md) expands the
shell checks to all 135 OSH fixtures. D accepts 2,594 of 2,760 cases,
including every case accepted by the Python shell. This comparison is
separate from the active YSH tests below.

The [December 20 replay](qualification/semantic-replay.md) covers all 84
active fixtures. D passed 1,100 of 1,163 cases, including all 1,087 Python
passes. The [audit](qualification/active-shared-failures.tsv) accounts for
the 63 remaining shared failures. It grants no exceptions to the test runner.
The replay includes separate shell and terminal results, the supported
source forms, and the [work required to deliver D through Grease](qualification/semantic-replay.md#delivery-through-grease).

Native D implements default arguments and bound methods, triple-quoted
strings, Unicode slices, shell arrays and variables, prompts, `bind`, `fc`
and `kill`. Interactive bindings require GNU Readline at runtime.
`read --raw-line --j8` and two static parameter operations go beyond the
Python reference. Coverage remains partial.

The active `ysh-object` case 9 requires a type error for bracket assignment
on a plain object, while Python currently accepts it. D retains this check.
Use dot assignment for plain objects. For indexable objects D checks for
`__index__` and writes the object's own slot without calling the getter.

The December 10 [hosted full-suite run](https://github.com/dilapidated-shed/oils/actions/runs/48587603654)
tested source `1db9fcb078de017c73e4bbf2b6d0abbdd7c08c22` on all 84 active YSH
fixtures. Native D passed 1,097 of 1,163 assertions, including all 1,087 that
passed in Python Grease. The
[run archive](https://github.com/dilapidated-shed/oils/actions/runs/48587603654/artifacts/16426492748)
contains the paired case results, executable and source-bound receipt. The same
source tree passed every case that passed against the separately built C++
Grease reference, which matched 1,088 assertions. Coverage of interfaces outside
these fixtures is still in progress.

The [November 30 checkpoint receipt](qualification/accepted-cases-49ab211.receipt.tsv)
continues to protect historical passes alongside the unchanged October 27
baseline. The current-host gate also requires every reference assertion that
passes in the active YSH suite.

## Host qualification

`qualification/run-inherited-spec.py` accepts the full inherited suite,
`--fixture <path>`, or `--focused compgen|word-eval|startup-eval`.
`qualification/run-shared-read.py` checks the separate shared OSH read fixture.
Both accept `--python2` and a fresh `--output-dir`. If omitted, the driver
creates a unique directory under `.build/qualification`. The focused suites
still execute the Grease wrappers in D. The host checks the tables against the
wrapper's fixture and range declarations and the expected number of comparisons.
The hosted full run also passes `--require-reference-parity`. It checks the
fixture inventory against the original YSH suite, includes the three Hay
fixtures in their original OSH mode, and fails for a reference-only match or a
timeout. The `active-ysh-paired.tsv` report records both shells' verdicts for
every case, including shared failures.
For a full local replay, use a checkout named `oils` and an output directory
beneath `/home`. Some inherited fixtures assert those path components.
The [shared-shell coverage inventory](qualification/shared-shell-coverage.md)
maps process, descriptor, signal, scope and option contracts to their tested
entrypoints and evidence.

A completed directory contains `receipt.tsv` with its scope, source revision,
candidate, reference and input identities, and the digests of validated tables
and logs. Check the receipt scope and the recorded digests before using a run
as evidence. Outputs without a completion receipt are diagnostics. A full
inherited run also prepares the executable aliases used by other Grease checks.

The same driver accepts `--observe completion` and `--observe smoke`. It
retains the expected and observed stdout, stderr, and exit status for each
process. Completion runs native OSH and the Oils reference against one
directory. The host records raw traversal order and scratch inventory as
NUL-delimited names and checks the substitution witness itself. The
filesystem must supply a nonlexicographic traversal order so the check can
detect sorting. The existing completion fixtures still run separately.

When intentionally editing, renaming, or reordering a checkpointed fixture,
add `qualification/checkpoint-case-migration.tsv`. Its columns are
`previous_fixture`, `previous_case`, `fixture`, `case`, `mode`, and
`fixture_sha256`. Include one reviewed mapping for each original case of every
affected fixture and a row with empty predecessor fields for each new case.
Use the destination fixture's exact byte hash. The gate carries both
historical floors across the mapping and initially records new cases as
observations. Existing protected cases require a mapped successor.

Review newly passing cases using a completed host receipt and its raw
results. Adopt them through a new source-bound checkpoint and receipt,
with the predecessor identities retained and the gate pointed at the new
checkpoint as part of the review. Keep fixture allowances and the October
floor in that review. An observed failure stays visible until the results
establish the change.

## Earlier checkpoints

The following overview records November 19 and earlier checkpoints.

The translation remains incomplete. The November 19 `help` continuation passes
**61 CLI/module suites and 60 library suites**. Native `help` and `--help` use
524 canonical topics and 34 embedded resources generated by the original
documentation pipeline. A D-only converter binds those bytes into the native
executable. The strict full-reference gate passes four unchanged original cases
and 72 additional cases in both implementations. Two original cases still hit
existing brace-expansion and command-position `@ARGV` parser gaps; the complete
six-case table retains those failures. Four relocated-executable controls match
the genuine full reference without a resource sidecar.
The idle full matrix records **903/1,119 native matches and 216 failures**,
four more matches than the hash checkpoint, with no regressions or timeouts.
The main minimal reference retains 1,045 matches and 74 failures on this
workspace; full-help comparisons use a separate original full reference.
Exact source identities and compatibility results are recorded in
[PORTING.md](PORTING.md) and [the November 19 host receipt](qualification/il0-help-2026-11-19/receipt.tsv).

Scoped extra descriptors now reach native builtins and external processes with
ordered duplication, nested restoration and closed-fd handling. Terminal read
supports silent input, prompts and unbuffered delimiter/count input; PTY tests
check restoration after normal input and a trapped exit. `read -t 0` follows the
reference readiness probe. In OSH, `read -t 0.5` gives the whole read half
a second, including retries. A timeout preserves partial input and returns
128 plus the platform's SIGALRM number. EOF still returns 1. The
[shared read check](qualification/run-shared-read.py) requires a strict
D pass on all 64 original cases, including escaped trailing whitespace.
Native mapfile/readarray and unset shell-array expansion
complete the preceding input slice. Persistent `exec` redirections now own their
Files beyond the command scope. Actual native exec replacement preserves PID,
supports `--` and `-a`, and retains ignored signal dispositions. All six
unchanged shared exec cases pass through the final runtime and actual Oils.
The native PID test rejects a fork-and-wait imitation. Native `ulimit` now queries
and sets all seven retained resources, with reference units, soft/hard selection,
infinity and checked integer conversion. All 16 unchanged shared ulimit cases
pass in D. Kernel tests verify actual limits and SIGXFSZ enforcement in child
processes. Builtin output is flushed before the next command, and retained local
assignment operands preserve spaces and literal patterns. These results do not
qualify a complete shell or managed package. Native `time` now measures the
whole following pipeline in the current frame, prints the reference's fixed
real/user/sys report, and counts shell CPU without adding child CPU. Three
unchanged shared timing cases pass in both D and Oils. Native tests cover
status/control flow, keyword boundaries, redirection ownership, nonrecursive
lookahead and same-header here-document body selection. Native `times` now reports
cumulative self and reaped-child user/system CPU counters using the target's
POSIX tick rate and exact C header ABI. Its unchanged shared fixture passes in
both D and Oils. Native tests check real CPU work, cumulative totals, tick
conversion, argument evaluation and output failures. Native `umask` now queries
and sets the actual process mask, including numeric and symbolic modes. Its
current full 24-case fixture records 22 passes and the same two failures as the
retained reference: `-S` and `-p` are parsed but ignored there. The strict 22-case gate
passes in both implementations. Kernel tests check created file/directory modes,
fork/exec inheritance, source/subshell scope and restoration after ordinary parse
errors. Strict write-and-flush diagnostics now repair the shared reporter/`try`
boundary. Failed reporting unwinds inner redirects before the outer `try`
reports status 1, preserving previously seeded `_error` and `_status` registers.
The parsed `json`, `json8` and `pp` paths use the same builtin I/O boundary.
Unhandled raw CLI I/O exits 2. This qualifies the tested paths rather than every
manual builtin handler or complete stderr wording.

Native `shift` retains the reference's signed arbitrary-precision cursor,
including accepted negative counts, silent excessive-shift status 1 and
unchanged typed `ARGV`. Shell functions, source, eval and regex replacement save
or share the complete positional frame according to their reference scopes.
Braced indices stay arbitrary precision until cursor cancellation and actual
array bounds are checked, including indices beyond 2^64 and leading zeroes.
Native `getopts` now retains the original interpreter's global byte cursor,
including its non-resetting behavior when OPTIND or argv changes. It preserves
the reference's diagnostic, silent-mode, stale OPTARG and partial-write order.
The actual minimal reference accepts one trailing LF in a destination name
through its Python regex fallback; this scoped quirk is retained. A stale
cluster cursor's internal failure exits 1 without running EXIT traps, while an
ordinary readonly failure still runs them.

Simple commands now prepare expanded words and eager typed arguments once,
then evaluate redirect operands and install descriptors, then evaluate prefix
bindings and dispatch. Lazy arguments remain unforced. OSH temporary variable
frames and YSH ENV overlays follow their separate retained scope rules.
Native `hash` now shares a cache with ordinary external execution and `exec`.
Successful lookup precedes fork, and cached paths survive PATH changes,
directory changes, deletion and permission changes. Reflection stays fresh;
`command -p` bypasses the cache; `shvar PATH=...` explicitly clears it.
PATH configuration distinguishes an unset value, an empty current-directory
search and a non-string value, including YSH's private `__defaults__` fallback.
Embedded NUL pathnames fail before C-string conversion instead of executing a
truncated path. Raw diagnostic I/O failures bypass top-level EXIT traps with
status 2 and preserve status 2 in children.

Native help preserves topic headers, terminal ANSI formatting, chapter URLs,
case-insensitive error-catalog heuristics and first-topic-only argument handling.
The applet language, resource route and version are captured before evaluation.
Native defaults embed the original generated data; explicit file and ZIP routes
retain their separate Python-reference compatibility contract. Main `--help`
preserves the reference's buffered completion behavior, including status 0 for
a failed final small-output drain and status 2 for a write failure in the body.

Native `compgen` generates word-list, file, directory, variable, and environment
name candidates. It preserves action order and duplicate matches. Directory
fallbacks and extra directory matches follow the original completion rules.

The native `--tool tokens` command reports source bytes and offsets for simple
commands, pipelines, logical lists, ordinary redirects, parameter operations,
typed arguments, closures, nested extended globs, procedure and function
signatures, shell functions, shell and YSH `case` arms, word arrays, multiline
commands, ordinary loops, timed and negated pipelines, selected blocks and
conditionals. OSH arithmetic subscripts and slices use the arithmetic lexer.
`--tool ysh-ify` rewrites supported shell syntax, including environment
bindings and adjacent here-documents, without executing the input. See the
[inspection replay](qualification/semantic-replay.md#inspection-without-execution)
for reference quirks and outstanding limits. Both commands
return status 2 before writing a partial report when they encounter a form
outside their translated grammar. `--ast-format abbrev-text -n` prints
abbreviated trees for supported commands and expressions, including redirects,
nested substitutions, arithmetic, `if` branches, plain shell assignments,
command environment bindings, tilde prefixes, procedures, and functions. It
also prints retained shell function bodies, control-flow commands, legacy and
expression `case` arms, common Eggex patterns, typed command arguments,
ordinary Places, closures, and shell parameter expansions in words and expressions. Additional
covered forms include literal command blocks, retained conditionals, extended
globs, and single retained assignments with indexing, append, or an unkeyed
array initializer. The source tree qualification compares exact CLI output
and status for representative forms and verifies that inspection has no file
effects.

The October 27 checkpoint's 39 CLI/module suites, 38 library suites, original
owner smoke and producer controls remain historical evidence. The final
November 19 help runtime's actual Icky Lua producer and all thirteen controls pass.
The preceding reporter/shift and umask controls remain historical evidence. The
producer uses the exact pinned compiler and private verified GCC13 support
mounted at the original path inside a namespace with a read-only root. A clean
same-host rebuild reproduces the current executable bytes. Full shared-shell
parity, independent ai-ci acceptance and Cat Food delivery remain incomplete.
The binary stays `ysh-d`.

An interactive stdin session uses GNU Readline for editing and history recall
when both stdin and stdout are terminals and a compatible shared library is
available. Redirected input or output and hosts without the library use the
plain interactive reader. The shell owns history expansion, entries and
persistence. The `!^`, `!$`, and `!*` selectors copy original word spelling
from the last simple command parsed in the previous entry. A `renderPrompt(io)`
function can supply the primary prompt, and `io.promptVal()` reads the values
used by prompt escapes. A foreground pipeline gets its own terminal process
group for input and Ctrl-C. External pipelines support Ctrl-Z, `fg` and
`bg`. A builtin that runs in the shell as the last stage can update
shell state. Suspension of such pipelines remains incomplete.

Interactive sessions report completed background processes and pipelines before
the next prompt, including after a blank line. An explicit `wait` still returns
the reaped job's exit status.

`ENV` is a YSH object. `propView(ENV)` exposes its current properties for
reading and editing. A command prefix adds a layer over the previous `ENV`,
and child processes inherit string values from those layers. Shell settings
such as the prompt and `PATH` use the base environment and defaults.
An unquoted leading `~` uses the configured `HOME`, with a fallback to the
current account's home. The `~user` spelling looks up the named account.

## Source map

The implementation currently follows these sources on the Oils/Grease line:

- `core/value.asdl` — YSH data values: `Null`, `Bool`, `Int`, `Float`, `Str`, `List`, `Dict`
- `ysh/val_ops.py` — truthiness, scalar stringification, exact equality
- `ysh/expr_eval.py` — numeric coercion, arithmetic, `++`, lazy `and`/`or`, comparisons
- `ysh/func_proc.py` — initial D user-function declaration, call, default, and lexical-frame path
- `builtin/io_ysh.py:Write` and `spec/ysh-builtins.test.sh` — scalar output arguments and basic output options
- `builtin/io_osh.py:Echo` and `spec/ysh-builtins.test.sh` — ordinary output words and the `-n` option
- `ysh/grammar.pgen2` — literal syntax and operator precedence
- `frontend/lexer_def.py` — decimal integer/float spelling used for numeric string coercion

## Implemented in the first slice

- `null`, booleans, decimal integers, floats, single-quoted strings, and list literals
- arbitrary-precision D `BigInt` values
- unary `+`, unary `-`, and `not`
- `+`, `-`, `*`, `/`, `//`, `%`, `**`
- `++` for strings and lists; dictionary merge exists in the value/evaluator layer
- lazy `and` and `or`, returning operands as YSH does
- `<`, `>`, `<=`, `>=`, `===`, `!==`, including chained comparisons
- YSH numeric-string coercion such as `'40' + 2`
- YSH precedence for power: `-2 ** 2` is `-(2 ** 2)`
- YSH integer division/remainder rules: `//` truncates toward zero; `%` rejects a negative divisor
- YSH's rule that exact equality is not defined on `Float`
- positional user functions with definition-time immutable defaults, lexical capture, and `return (expr)`
- nested `if` / `else if` / `else` command blocks, including return flow from selected branches
- parenthesized or bare-expression `while` blocks with `break` and `continue`
- expression `for` loops over Lists, Dicts, and Ranges, including index/key/value bindings
- scalar words, `$var`/`$[expr]`, and `@List`/`@[expr]` through `write`, with `--sep`, `--end`, and `-n`
- common `echo` output with scalar substitutions and `-n`
- first conventional command-position `alias`/`unalias` support, including same-line visibility and recursive expansion guards
- concatenated literal/`$var` words and simple double-quoted variable substitution

## Deliberately not in this slice

The expression slice above was the original boundary. Later slices include
declarations and mutation, dictionaries, functions and procs, loops, word
substitution, external execution, ENV, pipelines, command and file redirections,
read/source/eval, and selected JSON/J8 and collection operations. The workflow
smoke sequence covers these implemented paths. It does not establish complete
YSH compatibility.

The first alias slice covers named-command/unalias behavior, not the complete
inherited alias grammar (including trailing-space expansion and every compound
context). The focused Grease spec's command condition and descriptor redirects
now execute unchanged. This focused transcript is **not** a full spec-suite pass
or proof of complete option-group semantics.

The remaining acceptance dependency and current source ownership are recorded
in [PORTING.md](PORTING.md). The D CLI now provides a nonexecuting `-n FILE`
path, but the inherited YSH behavior suite has not passed against it.
Conventional aliases must follow the Grease reference frontend;
readable spellings must remain separate from changes in runtime meaning.

The CLI now keeps `-c` program text separate from its following argument words.
With a file invocation, following words populate the global `ARGV` list and
`$0` retains the complete file path, including spaces. Script/stdin/`-c` modes
return the last command's status instead of unconditional success. The legacy
single-argument expression diagnostic remains available. These entrypoint
repairs do not establish complete Grease compatibility. The producer continuation
now implements `set -e/-u/-o pipefail` and their disabling forms, command
conditions and negation, ordered descriptor redirections, expression command
substitution, and braced parameter/pattern removal. The unchanged FP IL-0
qualifier and its thirteen runtime/source-substitution controls execute through
the partial D runtime on Linux x86_64; the October 25 continuation reruns the
real producer and all thirteen controls successfully. These results do not qualify a managed
Grease package or discharge the remaining inherited-spec dependency.

The October 25 continuation adds native batch jobs, wait/fork builtins,
deferred traps, source-line tracking, and quote-aware IFS/glob expansion.
The combined inherited run is 799 matching cases and 320 failures out of 1,119,
with every match from the concurrent 777-case checkpoint preserved. The port
remains incomplete and named ysh-d; see [PORTING.md](PORTING.md).

Earlier continuations add real concurrent source pipelines and isolated
command substitutions, reference-derived option metadata and scoped option
cells, YSH startup defaults, expression-context failure propagation, and
distinct proc-status versus function-value returns. `ENV.PATH` and the exact
child environment now control native execution. The option table describes
reference availability; storing an option cell is not a claim that all of its
parser or runtime consumers have been translated.

The case continuation adds both YSH and retained shell-style case syntax,
lazy expression/word patterns, fragment-level quoting and POSIX fnmatch, and
an initial Eggex AST/ERE path with captures and conversion functions. All 18
unchanged case fixtures pass. The unmodified list/math standard-library files
now load. A subsequent continuation adds first-class Eggex values, frozen
splices/converters, regex comparisons, search/leftMatch and named capture
methods. Case acceptance does not qualify the entire regex subsystem.

The data-output continuation adds reference JSON/J8 indentation and
type/cycle handling, toJson/toJson8, diagnostic cycle markers, and measured
pretty printing for translated data values and ranges. Expression display and
`pp value` share that printer. The inherited function fixture now passes all
26 cases. The subsequent decoder implements strict JSON and J8 input, error
positions, and codec functions. Captured-frame Places and here-documents now
support the shared read paths. JSON/J8 passes 59/64 inherited cases; retained
shell arrays/arithmetic and objects still leave failures in that fixture.
Identity comparisons, glob comparisons and floatsEqual are translated; the
remaining heap-value display, terminal styles and value variants need work.
The regex fixture passes 29/29, regex APIs 40/40, and strings 29/29. Native
double-bracket conditions, retained if/then/fi, typed/named/block proc arguments,
captured Command/Expr values, and lazy replacements now support those cases.
Objects have own properties, prototype lookup, bound methods, and invokable
procs; 13/15 object assertions match. The eight context cases pass. Retained
shell arrays have distinct values and assignment/expansion paths. These are
still partial subsystems: full arithmetic, shell grammar and builtins,
namespaces/modules, reflection, I/O iteration, interactive behavior, and
independent acceptance remain open.

The retained-control continuation adds shell functions, for/while/until loops,
dynamic shell-call frames, shared status/capture/argument state, deferred
function redirections and here-documents, and restoring cd blocks. Definition
checking follows the reference's var/setvar rules and nesting restrictions;
annotation syntax is parsed without adding type enforcement. Control flow
matches 9/9 inherited cases, assignment 18/22, procs 31/38 and scope 9/26.
Those counts leave the larger translation and inherited acceptance incomplete.

The I/O continuation adds isolated stdout/stderr capture, shell-filtered and
libc glob APIs, eval bindings and ordered frame capture, lazy typed arguments,
parseCommand, stdin iteration, and descriptor-based raw/byte reads. The I/O
method fixture matches 9/9 cases, eval 17/31, for 19/20 and assignment 19/22.
The test-only Python reference build is now available to fixtures that
explicitly request it; it is separate from the D language-execution path.

The attribute continuation preserves capitalized-command attribute blocks through
deferred execution and translates the reference's byte-based IFS splitter.
The split/shSplit/maybe functions, ordered pipeline status and frame-variable
display now execute natively. All 1,119 inherited cases were rerun with no
regression: eval matches 26/31, function builtins 9/10 and procs 32/38.

The directory continuation adds shvar binding restoration and a shared native
directory stack for cd blocks, pushd, popd and dirs. Pwd uses the shell's saved
logical directory. Shell special parameters now share native evaluation between
words and expressions. Eval matches 28/31 and scope 12/26; the full inherited
run and unchanged repeats retain all prior matches. Two initial timeouts and
their same-limit whole-fixture repeats are preserved in the ledger.

The `ysh-d` entrypoint enables `ysh:all` before applying CLI overrides. The same
binary, invoked as `osh-d`, supplies the reference's default OSH option state
for inherited tests that explicitly enable YSH features. This diagnostic mode
does not establish a complete OSH port. `shopt` prints and queries real option
cells, and scoped blocks unwind them across returns and errors.

Untranslated syntax continues to fail closed; each new feature should arrive with its corresponding YSH behavior tests rather than guessed scaffolding.

## Build and run

The current native module loader embeds the original `stdlib/` resources as
text through D import expressions. Builds require `-Jstdlib` in addition to
the source and pinned runtime import paths. The workflow includes this flag
and treats changes under `stdlib/` as material build inputs. The language
implementation remains incomplete; the module fixture matches 26/29 and the
retained Lua producer and all thirteen controls pass on this host checkpoint.

The acceptance compiler is the Mars/Icky-DMD line in `dilapidated-shed/ick`, with its matching pinned druntime and Phobos. The workflow in `.github/workflows/ysh-d.yml` reconstructs that toolchain from exact commits, compiles all translated modules directly with Icky DMD, runs their unittests, and then runs the CLI smoke cases.

The native CLI's `--version` output embeds the first line of the source-owned
`oils-version.txt` and explicitly names this partial D implementation. Builds
therefore require `-J.` as well as `-Jstdlib`. The
[version attempt](../../examples/autogenerated/native-cli-version/attempt.md)
records the actual retained-consumer failure and the focused source/host gate;
version output does not establish whole-language or managed-package admission.

LDC remains a bootstrap compiler for building Icky DMD; it is not the compiler used to accept the translated YSH source.

A successful CLI smoke prints:

```text
7
```
The command-line printer is only a stable diagnostic representation for the D port. It is not yet the full YSH/J8 display layer.

## Integer representation

`core/value.asdl` specifies `BigInt`, while the current Python/C++ `mops` implementation still uses an int64-sized representation and explicitly says it wants to become heap-allocated integers. This D slice uses `std.bigint.BigInt` directly. That is closer to the declared value model, but it means overflow-boundary parity with the current implementation is a question for explicit compatibility tests rather than an accidental property of the port.

## Translation rule

When behavior is unclear, prefer this order of evidence:

1. YSH specification and grammar
2. YSH/OSH spec tests
3. typed Python implementation
4. generated/native C++ as implementation evidence

Do not mechanically transliterate generated C++ into D.
