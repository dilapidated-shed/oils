# What should Grease preserve?

An early experiment for the design after translation. The reference and the D
port both turn `xxbQ` into `Q` when asked to trim an initial `a` or `b`.
Agreement would reward this error. A different comparison rewards D for
*disagreeing* with the C++ dictionary implementation. Neither executable gets
the deciding vote.

* [Implementation review and repair order](implementation.md)
* [Cost of source locations, comments and punctuation searches](source-cost.md)
* [Sharing source text across repeated eval calls](eval.md)
* [Case arms, escaping and completing an unfinished command](case.md)
* [Argument order, binding time and composed prompts](effects.md)
* [Eggex choices, source roles and invisible keyboard input](source-roles.md)
* [Observation protocol and reproduction](protocol.md)
* [Measured tables](evidence/manifest.tsv) from the [reviewed source](https://github.com/dilapidated-shed/oils/commit/abf4b741921f5a5fd87708401e4b1883011133fb)

## Which assumptions are still necessary?

Andy Chu [prototyped the parsers in Python](https://www.oilshell.org/blog/2016/10/10.html)
because it let him check ideas against real programs. In [2017](https://www.oilshell.org/blog/2017/06/24.html)
he made a good case for testing observed behavior so compiler internals could
change. In [2019](https://www.oilshell.org/blog/2019/08/22.html) he explicitly
considered a separate language free of legacy features. Time and the burden of
maintaining OSH mattered. His [2026 retrospective](https://oils.pub/blog/2026/06/grants.html)
questions the distribution upgrade strategy and puts more emphasis on reading
code when writing it gets cheaper.

My recommendation is to maintain compatibility at two independently testable
boundaries. Old source can select its old grammar. New source should declare
the grammar once per module. Keep the ability to run existing programs, including
their exact argv, byte streams, working directory and exit conventions. An old
program cannot observe how its caller spelled a list. It can observe whether
it received an extra empty argument. Test migration cost separately by counting
actual edits and changed external behavior on pre-existing scripts.

[Tom Duff's rc](https://9p.io/sys/doc/rc.html) makes argument lists fundamental,
records stage statuses and exposes an in-memory environment through files.
A file interface implies neither permanent storage nor a particular kernel.
[Nushell's external pipeline example](https://www.nushell.sh/book/pipelines.html)
illustrates another trap. Rendering a structured table for a person can put its
decorative borders into a program's data. Keep display a separate operation.
Consider [structural protocols](https://peps.python.org/pep-0544/) for the
operations a consumer needs, such as reading bytes, seeking or publishing a
name. A directory, a virtual namespace and an index can satisfy different
subsets. Require a stronger facility only when the operation demands it.

## How many tests distinguish the failures?

[Test Coverage as a Spanning Basis](https://isomorphismes.tumblr.com/post/85452812809/test-coverage-as-a-spanning-basis)
asks when two tests already cover the failures a third catches. There are two
useful meanings of coverage here.

1. Detection compares each faulty program with a correct program.
2. Diagnosis compares every pair of programs, including two different faulty ones.

For one concrete task, deliver a list to an external program unchanged. Run a
correct forwarder and nine deliberately wrong Grease forwarders. Each input
produces an observation for every program. There are 45 unordered pairs.
A pair is distinguishable if *any* selected input produces different observations.
Each row contributes a set of separated pairs. Combine rows by union. This
makes redundancy exact on this panel without assuming errors superpose linearly.

The experiment exhausts all 8,192 subsets of 13 inputs. Both executables gave
the same [frontier](evidence/frontier.tsv). For exactly three inputs and only
pass/fail per observation, these are the best simultaneous outcomes.

| Inputs | Faults detected out of 9 | Pairs separated out of 45 |
|---|---:|---:|
| Edge spaces, empty tail, mixed | 7 | 39 |
| Edge spaces, mixed, tab | 8 | 37 |
| No arguments, mixed, tab | 9 | 30 |

Now hold the last three inputs fixed and keep successively more of their
output. Every row below uses the **same executions**.

| What survives | Pairs separated | Fewest inputs to separate all 45, choosing again |
|---|---:|---:|
| Equal or unequal to expected | 30 | 8 |
| Minimum byte edits to expected | 42 | 5 |
| Exact bytes | 45 | 3 |

The conflict between detection and diagnosis is real under that first
observation rule. It disappears here when the observer retains bytes.
[Full results](evidence/basis.tsv) also show a blind spot. Before adding the
tab input every program that split only on tabs looked healthy. More repetitions
of the other inputs could never have exposed it. The panel contains **application
mutants**. No fraction of the shell's fault space has been estimated.

## Three kinds of design choice

**An unavoidable conflict for one reader.** A job produces 16,384 bytes. The
last validation can still fail. Before telling the shell to commit or abort,
an independent process reads the public name and opens a descriptor. At all
seven [release sizes](evidence/publication.tsv), exposing *k* useful bytes early
also exposed *k* bytes in the failing history. The two histories are identical
when the reader sees those bytes. No later rename can make that reader forget
them. A private preview and a committed name serve different readers. Reopening
after a successful rename saw the complete file. A descriptor held across
the rename still read the earlier prefix. This experiment does not measure
crash durability or multi-file transactions.

**A conflict conditional on what the shell knows.** In each of 15 sessions
the first executable changes once between calls 1 and 16. Move the change
through every possible gap. Repeat by creating a higher-priority executable
without changing PATH. Both binaries gave the following totals per scenario.
[Lookup observations](evidence/lookup.tsv) include the actual program output
comparison with `type -P`.

| Invalidation rule | Explicit resets | Stale launches out of 120 after change |
|---|---:|---:|
| Never | 0 | 120 |
| Every 8 calls | 15 | 56 |
| Every 4 calls | 45 | 24 |
| Every 2 calls | 105 | 8 |
| Every call after the first | 225 | 0 |
| At the known change | 15 | 0 |

Those are counts of resets, not their duration. The last policy has information
the others lack. The shell knows about a PATH assignment. Arbitrary filesystem
changes require another source of information. Make fresh lookup, a named path
and a pinned executable distinct operations. A pathname can itself be replaced.
A cache should be a rebuildable index over names, with one contract for
inspection and dispatch. If a kernel can supply a reliable directory generation,
compare it with rechecking candidates in user space, including missed events,
renames and the lookup-to-launch interval. The event row measures the value
of that information. It does not establish the cost of providing it.

**A false tradeoff.** Partition six copies of `a` in every possible way.
Each of five gaps is a newline inside an argument or a boundary between
arguments. Raw newline termination maps all 32 lists to one 12-byte message.
NUL termination keeps all 32 distinct in exactly 12 bytes, [on both shells](evidence/framing.tsv).
For equiprobable lists that recovers five bits. The remaining price is reader
compatibility. A line reader cannot handle arbitrary names this way. No change
to the kernel is needed.

## What different users get to decide

| Task | Protect first | Vary and measure |
|---|---|---|
| Extract one human-readable command result | Declared normalization | Trailing line feeds and embedded zeros removed, distinct results |
| Archive a binary response | Exact bytes including empty and NUL | First output, buffering, memory, round-trip loss |
| Inspect a long-running job | Visible progress | Bytes released before the final verdict, time to cancel |
| Publish an authoritative result | No unvalidated bytes visible | Publication delay, storage, cost to recover |
| Read somebody else's script | Predict arguments, effects and error location | Wrong predictions by kind, repair time and edits |
| Launch many short commands | Chosen identity and environment | Startup, stale calls, work per lookup |
| Transform data repeatedly | Exact fields, order and numbers | Cost versus input size, match density and edit position |

Only measurements with linked evidence or recorded in the review were run.
Real users may prefer different places on a curve. A threshold such as zero
lost bytes for an archive disqualifies a result for that task. Passing it earns
no bonus that can hide failures elsewhere.
