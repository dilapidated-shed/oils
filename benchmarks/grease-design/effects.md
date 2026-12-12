# When does a call do its work?

## Why an identical result can hide a difference

```grease
var events = []
func mark(x) { call events->append(x); return (x) }
func f(x, y; k) { return ([x, y, k]) }
var result = f(k=mark('k'), mark('x'), mark('y'))
write -- @result
write -- $[join(events, '-')]
```

Both implementations bind x, y and k to the same values. The Python evaluator
in `ysh/func_proc.py` processes positional expressions, then named ones.
Compiled Grease and the previous D produce `x-y-k`. D now produces `k-x-y`.
The distinction matters when a call writes a file, changes a variable or fails.
If k fails here, neither x nor y runs in revised D. Effects already performed
are retained. To preserve the earlier behavior, write
`f(mark('x'), mark('y'); k=mark('k'))` or use explicit temporaries.

In D each eager argument and spread runs at its written position. Binding
still separates positional values from names. Duplicate names keep the last
value and do not cancel the earlier evaluation. Lazy arguments still wait for
a request. Mixed call trees include `source_order` when the separate arrays
would lose interleaving.

A value pipe evaluates its input before looking up its target and evaluating
extra arguments. Composition resolves the functions when it is constructed.
A nested call can resolve its outer name even earlier. In the rebinding test
the very same sequence of callbacks yields 14, 104 or 8 depending on which
version of a name is visible at lookup. Optimizing by expanding a pipe to
a nested call would change observable behavior.

## Measuring the cost of reordering

Fix the relative order of three positional and three named arguments.
There are 20 ways to interleave them. Record each visit, the eventual
bindings and, in separate runs, a failure at each of the six positions.
For a successful call, count pairs whose execution order reverses their
order in the file. For a failed call, compare the visited set to the
written prefix through the failing expression. Count extra and skipped
visits separately. A visit includes the expression that raises the error.

For each ordinary or spread form the compiled and parent D runs averaged
4.5 reversed pairs out of 15. Among 120 failures, 45 visited a later
expression and 45 skipped an earlier one. Revised D had zero in each
category, also for both corresponding pipe forms. All successful calls
returned the same values.

The mean of 3.5 visits before stopping is identical under both rules on
this balanced sample. Conditioning on a positional failure gives 2 visits
under the old rule and 3.5 under the new one. For a named failure the
figures are 5 and 3.5. Cost depends on the distribution of failures and
the work done by each expression. With visible effects the caller needs
to be able to decide which effects precede the check.

## A function without a single module

A composed prompt can have leaves from different modules. Reading a
module frame directly from the composition crashed D. Saving only the
outer frame also let an ordinary wrapper change imported error state.
A prompt and `push-registers` now give visited module frames temporary
register cells, restoring the saved cells even when the callback fails.
Changes to ordinary variables remain visible. D can have distinct error
views across modules outside the scope. Compiled Grease shares them.
Compare each view to its own pre-prompt state. D also exposes `_status`.

## Reproduction

Run the observers from this directory with Node 20+ on Linux, with core
dumps disabled because the previous executable can crash. Use absolute
paths for C (compiled Grease), P (parent D at `26a5a0f5`) and D (revised D).
Each writes TSV to standard output. Timing includes process startup.

| Observer | Executables in order | What it distinguishes |
| --- | --- | --- |
| `arg-order.mjs` | C P D | Interleavings, returned values, fault prefixes |
| `arg-special.mjs` | C P D | Lazy evaluation, duplicates, spreads and command calls |
| `binding.mjs` | D C | Name lookup time under rebinding |
| `prompt-compare.mjs` | C P D | Changes to main and imported register views |
| `prompt.mjs` | P D | Pipes and pseudo-terminals, including failure paths. Requires util-linux script |
| `chain-depth.mjs` | P D | Flat pipes, compositions and addition under the same stack limit |
| `inspect-keys.mjs` | C P D | Eggex trees, source spelling, diagnostics and separately reported limits |

Flat binary evaluation uses heap storage proportional to the length of
the left branch. The test reaches 65,536 operations with an 8 MiB stack.
It also uses a counting function on smaller chains since repeated conversion
to a string alone cannot detect dropped calls. Nested right branches,
parentheses and tree printing can still consume the native stack.

The small Eggex sample compares printed syntax trees. Full-file tokens,
tuple rendering and validation by the formatter have separate known gaps.
None of these experiments measures typing speed or readability.
