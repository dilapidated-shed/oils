# Trying Grease with a programmer’s keyboard

A [keyboard design note](https://github.com/isomorphisms/programmers-keyboard/blob/a12cf20ee54d608aeb8eee1de49490fd083090cc/notes/composition-and-piping.txt) distinguishes sending a value from constructing a function.
The D parser now gives those operations separate tokens. These first key
assignments are provisional. Each character survives saving the program as
ordinary UTF-8. No input device or preprocessor is required.

For evaluation order, failure and name lookup, see
[When does a call do its work?](../../benchmarks/grease-design/effects.md).
D evaluates eager arguments in written order, including interleaved named
arguments. Compiled Grease evaluates positional arguments first.

## Apply now or build for later

```grease
func add1(x) { return (x + 1) }
func twice(x) { return (x × 2) }
var transform = add1 ≫ twice
write -- $[twice(add1(3))] $[3 ▷ add1 ▷ twice] $[3 ▷ transform] $[(twice ∘ add1)(3)]
write -- $[3 ▷ twice ▷ add1]
```

The first four answers are 8. The last is 7.

| Form | Meaning |
| --- | --- |
| `x ▷ f` | Call `f(x)` now. |
| `x ▷ f(y)` | Evaluate x once, then resolve f, then evaluate y. Call `f(x, y)`. |
| `f ≫ g` | Make a function that runs f first and sends its single result to g. |
| `g ∘ f` | Make the same function in mathematical order. |
| `producer \| consumer` | Connect processes by a byte stream as before. |

Composition takes a snapshot of the callable values. Rebinding a name
later leaves the stored function intact. The first stage gets all positional
and named arguments. A list result stays one value. A failing stage stops
the chain. A loop can assemble a long chain without nesting native calls.

Arithmetic and ranges bind more tightly than composition. Composition
binds more tightly than the value pipe, which binds more tightly than
comparisons. Use parentheses when changing composition direction.
`x ▷ f ≫ g` applies the composite. To supply extra arguments to the first
stage, write `x ▷ f(y) ▷ g`. The ASCII shift operator `>>` still shifts.

## Give each star a job

```grease
func area(w, h) { return (w × h) }
var sides = [6, 7]
write -- $[area(…sides)] $[6 ▷ area(7)]
write -- ✱.grease
```

`×` multiplies numbers. `…` expands a list at a positional call site
or a dictionary in the named section. An unquoted `✱` in a command
word expands paths. Quote it to pass it as data. A variable containing
that character cannot introduce a new wildcard. With YSH's simple word
evaluation, a variable containing an ASCII star next to a literal `✱`
also stays literal. Ordinary quoted text is never rewritten.

```grease
var text = b'aa\nb'
var line = / ⊢ 'a' ⋆ ⊣ /
var whole = / ⟪ 'a' ⋆ ⟫ /
write -- $[text ~ line] $[text ~ whole]
```

This prints true then false. `⊢` and `⊣` delimit lines at LF. `⟪` and
`⟫` delimit the entire original subject, including any final LF. Starting
a search partway through the string leaves those boundaries in place.
`⋆` repeats the preceding Eggex atom zero or more times. If that atom
is a quoted word or an interpolated choice, the whole atom repeats.

### Intentional differences from the older implementations

* `'xxbQ'.trimStart(/ 'a' | 'b' /)` now keeps the entire string. The old
  result was `Q` because the prefix restriction applied only to `a`.
  The same rule applies to suffixes and to an escaped literal dollar.
* A spliced choice stays grouped under concatenation and repetition.
  The compiler hides any parentheses it introduces from numeric and
  named capture access. Exporting an Eggex as a plain ERE raises a type
  error if it would expose extra captures or lose explicit boundaries.
* `leftMatch` must begin at the requested position, even in newline mode.

The explicit boundary keys currently require glibc. The existing POSIX
regex engine still rejects embedded NUL. The old ASCII forms remain usable
for comparison. This experiment covers function calls, command words and
Eggex. It adds no C pointer, Perl typeglob or shell job-control syntax.

## Inspect what was typed

An initial `|` or `or` can lay out Eggex alternatives. Write `''` for an
empty alternative. Expression tokens now retain the written glyphs
and distinguish them from quoted text. See [source roles and invisible
characters](../../benchmarks/grease-design/source-roles.md) for the
precise input changes, compatibility notes and independent tests.

## Reproduce the observations

From the repository root, supply paths to the new D, compiled YSH and
previous D executables. Choose fresh output directories.

```grease
node benchmarks/grease-design/flow.mjs $candidate $compiled $previous
node benchmarks/grease-design/boundaries.mjs spans $candidate
node benchmarks/grease-design/measure.mjs observed native $candidate previous $previous cpp $compiled
```

The pre-existing [design measurements](../../benchmarks/grease-design/README.md)
use the same compiled control. In a local Linux run, each older implementation
removed 18,756 excess bytes across 126 affix probes, with a worst loss of
4,097 bytes. The new D build lost zero. Splicing a choice between anchors
gave five false positives in twelve words on each older implementation and
zero in D. The grouped controls passed throughout.

The flow observer independently evaluates 25 integer affine functions
in all 625 ordered pairs. It checks three inputs per pair in both directions.
The older shells run ordinary nested calls. D also runs pipes and both
composition spellings. Reversing the stages changes the intercept and
preserves the slope, so the absolute difference is independent of input.
113 pairs commute. The mean absolute reversal error over this grid is 2.624
and the maximum is 12. The 1,875 input rows give only 625 order comparisons.

For these names and spaces, `g(f(x))` uses 7 UTF-8 bytes and two levels of
parentheses. `x ▷ f ▷ g` uses 13 bytes and no parentheses. The composition
forms use 12 bytes and one level. These figures say nothing yet about
typing time, misreading or repair on an actual keyboard.

The boundary observer derives expected byte positions directly on every
string of length zero through four over a, b and LF. It checks 17,504 spans
across search modes, flags and starting positions. The repetition observer
checks 605 matches over a, b and x. Both had zero disagreements on Linux
with glibc. Larger inputs, other platforms and human use require separate
experiments.
