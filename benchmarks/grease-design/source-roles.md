# What does a key do here?

## One spelling can hide two different bugs

```grease
var pat = / | 'a' | 'aa' /
var hit = 'xaa'.search(pat)
write -- $[hit.start(0)] $[hit.group(0)]
```

The first match is at byte 1. Of the two alternatives starting there,
`aa` is longer. Compiled Grease and earlier D both reported an empty
match at byte 0. Try the same pattern on `aa` to separate the causes.

* [The grammar](../../ysh/grammar.pgen2) permits an initial separator
  in the regex production. [The reference transformer](../../ysh/expr_to_ast.py)
  visits children 0, 2, 4 and so on in `_Regex`. With a leading separator
  these are the separators. Compiled Grease drops the alternatives.
* Earlier D created an empty branch in addition to the intended alternatives.
  On `aa`, that empty branch loses to a longer match at the same position.
  On `xaa` it wins by starting earlier.

Revised D treats one initial `|` or `or` as layout. Put `''` in the pattern
to request an actual empty branch. Empty groups, empty patterns and missing
branches after a separator are syntax errors even when just formatting.

For each separator we tried the 30 ordered pairs and 120 ordered triples of
distinct strings drawn from a, b, aa, ab, ba, bb. Each was searched in the
40 subjects of length zero to three over a, b, x. These are 6,000 searches
per spelling, with the same subjects and choices reused. The independent
oracle scans offsets and picks the longest literal at the first matching
offset. Errors in start and length sum absolute byte differences across
the 3,836 cases with an expected match. Extra matches have no expected span.

| Leading separator | Extra matches | Wrong spans on real hits | Start error | Length error |
| --- | ---: | ---: | ---: | ---: |
| Compiled Grease | 2,164 | 3,836 | 1,608 | 5,380 |
| Earlier D | 2,164 | 1,312 | 1,608 | 1,736 |
| Revised D | 0 | 0 | 0 | 0 |

Both separators give this result. Ordinary alternatives and four patterns
with explicit empty strings are controls. This finite sample doesn't test
locale-dependent character classes or all nested patterns.

## Source inspection

The token observer constructs programs out of labelled UTF-8 fragments.
It compares the exact byte stream, exact token ranges, and the fraction
of bytes attributed to the expected operation. Range F1 is twice the
number of shared ranges divided by the total number of ranges on both
sides. A wrong label can preserve every boundary. Splitting a literal
can preserve every label. The observer injects both defects as controls.

The parser supplies expression spans within commands. Expression mode
uses the D lexer and recovers intervening spaces and comments from the
source. A nested command in an expression gets its own command context.
No expression is evaluated. Unsupported syntax still fails before any
partial report. Ordinary shell-word command substitutions and here
documents remain outside this token implementation. Grease D emits one
end token even where the reference emits two for `call f(x)` at EOF.

Comma syntax now produces an `expr.Tuple` with its own starting token.
The runtime value is still a List. A bracketed list keeps its brackets.
Use `[x,]` for a singleton list. A bare singleton trailing comma is now
rejected. In `case ((a,b), c)` D accepts nested tuple syntax. A space
after the first parenthesis avoids the reference arithmetic ambiguity.

## Invisible characters

The experiment inserts U+FE0E, U+FE0F, U+200D and U+200B directly after
16 operator keys. These are constructed inputs. No keyboard or input
method was observed. Operators reject these suffixes with a code point
and a zero-based byte column in the original line. This is a byte
coordinate, independent of the way a terminal displays a grapheme.

Quoted literals preserve their bytes. ASCII shell globbing stays available.
With a visually similar filename the mark may be the intended data.
To match a name containing U+FE0F after the wildcard, make it explicit.

```grease
var tail = u'\u{fe0f}'
write -- ✱$tail.txt
```

The language should never silently delete such a character from a path.

## Repeat the comparisons

Use Node.js 20+ on Linux with paths to compiled Grease, parent D at
`41e58d41` and revised D, in that order. Run each observer from this
directory. The output is TSV. The argument names below stand for the
three absolute executable paths.

```grease
node choice.mjs $compiled $previous $revised
node inspect-keys.mjs $compiled $previous $revised
node token-audit.mjs $compiled $previous $revised
node invisible.mjs $compiled $previous $revised --check-key-errors
```

The nine former inspection boundary cases are now asserted in
`inspect-keys.mjs`. Do not add observer row counts together. Some of the
same expressions appear in several experiments.
