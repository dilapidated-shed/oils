# When does a backslash mean a character?

The existing `stdlib/ysh/quote.ysh` tests for carriage returns and newlines in
a function. The same two bytes can mean a character, a pattern or a shell
word. Giving the keyboard a separate action for each operation helps only if
the parser, inspection and interactive editing retain the distinctions.

```ysh
case (u'\r') {
  (\r) | (\n) { echo 'line break' }
  / \x7a /     { echo z }
}
```

The first line of patterns contains two character expressions. The next
line contains Eggex. Moving `\x7a` inside parentheses should fail, as should
putting a bare `\r` after `echo` in YSH mode. A reachability optimization must
still reject invalid syntax in an unselected arm.

Finding the end of a function requires knowing which grammar owns a brace.
It does **not** require deciding whether a particular variable was declared.
A trial that made the example work passed the entire character matrix and
quoting probe, yet rejected a function mutating its own parameter in an arm.
The enclosing parser now checks declarations in source order with parameters
installed. During Tab completion the parser receives the pending lines, but
Readline owns just the current line. When the enclosing grammar supplies no
word at the cursor, choose the physical line before running any completer.
An empty result is a valid answer. Retrying after it could duplicate effects.

## Repeat the observations

From the root of an Oils checkout run Node 20 or newer on the indicated
file in `benchmarks/grease-design/`. Supply three absolute executable paths
in order, compiled Grease, previous D and candidate D. The quote probe takes
only compiled Grease and candidate D. Each observer writes a TSV. The
baseline is descriptive. A candidate miss, timeout or signal fails the run.
Use Linux with util-linux `script` for the terminal observer. The reference
for these probes was the compiled YSH at `5651cf97a1b5042f24f14112a7ade9a1518eb0bc`.
The observers disable leak checks when running the sanitizer build.

| Observer | What counts |
| --- | --- |
| [case-matrix.mjs](case-matrix.mjs) | Expected exit, stdout and diagnostic presence across pattern positions and shell controls |
| [quote-probe.mjs](quote-probe.mjs) | Import the original module through several paths. Check actual escaping by sh, make and ninja, plus CR and LF errors |
| [case-scope.mjs](case-scope.mjs) | Scope, nested syntax, unselected arms and surrounding code with independent answers |
| [case-bytes.mjs](case-bytes.mjs) | Exact bytes and status. Reject invalid Unicode scalars. A NUL regex must never silently match z |
| [inspect-arms.mjs](inspect-arms.mjs) | Compare reports byte for byte. Label shared-token identity normalization, malformed input and unsupported token reports separately |
| [completion-contexts.mjs](completion-contexts.mjs) | Send actual Tab in a pseudo-terminal. Check the eventual output and the number of registered callbacks, including an empty result |

The compiled build emits invalid UTF-8 for two out-of-domain scalars and
reports a match for four NUL pattern spellings. Those are useful
counterexamples to using reference agreement as the objective. A command
that parses can still lack an inspection report. In particular these tests
make no claim of full-module token support. The rows overlap, often heavily.
They measure these choices of inputs and implementations only.
