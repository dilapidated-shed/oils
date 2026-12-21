# Editing a Grease command

Start the patched executable with `--edit` as its first argument in a terminal.
Enter `write red blue` at the source prompt. At the edit prompt try these
actions one line at a time.

```text
options
named:sep
ask
replace:', '
source
undo
undo
quit
```

The first query offers `sep end json j8 n`. Choosing `sep` produces
`write red blue (sep ↦ ⟨⟩)`. The angle brackets show the selection and never
enter the buffer. The first undo removes the value, the second removes the
new argument. To try the edited command, run its source separately.

```grease
write red blue (sep ↦ ', ')
```

It prints `red, blue` followed by a newline. Nothing in the editor submits
the command. It runs before startup scripts or history, in a separate mode
from the ordinary Readline prompt and its completion callbacks.

## An unfinished call

Enter this entire line, ending immediately after `fac`.

```text
func scale(x; factor=2, offset=0) { return (x × factor + offset) }; write -- $[scale(7; fac
```

| Action | Observation |
| --- | --- |
| `options` | The prefix matches `factor` in the earlier declaration. |
| `named:factor` | The value slot following `factor ↦` is empty. |
| `replace:3` | The expression now has a value. The two missing delimiters stay unwritten. |
| `options` | Only `offset` is unused. |
| `close` | The lexer and parser have verified the suffix `)]`. Append it. |
| `start` | Move to `write`, after the preceding definition. |
| `source` | Show the resulting buffer without selection marks in the terminal. |

Running that completed line separately prints 21. For nested calls the
innermost site at the cursor supplies the names. `next` and `prev` visit
fields in source order. A compound value is selectable as a unit before
descending into its calls. The name of a named argument belongs to its
value. Selecting it again targets the same value, including an old spelling
such as `factor=2`. Editing never sorts the arguments.

## Spelling and meaning

The [keyboard discussion](https://github.com/isomorphisms/programmers-keyboard/issues/8)
asks for operations that can be bound without making punctuation the interface.
The editor writes `name ↦ expression` in calls. It uses a typed argument
group after the words of a command. The glyph is provisional. A mapping
from a parameter to a supplied value is a useful reading here. Using the
same glyph for a lambda would make that reading ambiguous. A language with
lambdas would have to revisit the choice.

| Trial source | Existing control | Meaning |
| --- | --- | --- |
| `write red blue (sep ↦ ', ')` | `write --sep ', ' -- red blue` | Join two words. |
| `scale(7, factor ↦ 3)` | `scale(7; factor=3)` | Supply one positional and one named value. |
| `7 ▷ scale(factor ↦ 3)` | `scale(7; factor=3)` | Apply now, passing 7 first. |

The new spelling works directly in saved source, with no keyboard or rewrite
pass. It has a separate token and a retained binder in the syntax tree.
Variable assignment and parameter defaults still use `=`. In quotes and
ordinary command words the glyph stays data. The earlier [flow operators](semantic-keys.md)
retain their meanings. A command pipeline still transports bytes.

The dedicated form lets the editor add an option after ordinary operands
without moving them. It also gives switches explicit Boolean values. The old
forms remain useful controls. This experiment settles neither the final
alphabet nor which old forms should survive. It measures no typing speeds.

### write

The [same declarations](source/yshd/write_options.d) drive discovery and
dispatch. `sep` and `end` take Str. `json`, `j8` and `n` take Bool.
Legacy flags stop at `--` or the first operand. A flag consuming a word
also consumes a following `--` as its value. A typed option overrides the
corresponding flag. Effective `n` suppresses the ending and `json` takes
precedence over `j8`. Explicit duplicate names still evaluate in written
order and the last value wins. The editor refuses an ambiguous selection
by name. Navigate to the intended occurrence instead.

## Interface for a host

Use the executable with argument vector `--edit SOURCE BYTE ACTION ...`.
`BYTE` is a zero-based UTF-8 byte boundary or the word `end`. Supply each
action as one argument. Without actions on a pipe, the process emits an
initial state and accepts one action per line until EOF or `quit`. With a
terminal it displays the selection and offers `source` and `quit`.
The D entry point for an in-process consumer is `CommandEditor.step`.

| Action | Effect |
| --- | --- |
| `show` | Return the current state. |
| `next`, `prev` | Select a field, including a quoted word, redirect target, callee, argument or spread operand. |
| `start`, `end` | Move within the enclosing top-level statement, including a whole pipeline and excluding sibling statements. |
| `word:WORD` | Add one parsed command word before typed arguments. |
| `named:NAME` | Select a unique supplied name or open a declared argument for editing. |
| `replace:SOURCE` | Require a single replacement field of the same role at the same position. Supply Grease quotes for a string. |
| `close` | Accept the verified closing suffix after filling holes. |
| `undo` | Restore the previous source, cursor and selection. Queries and rejected edits add no history. |
| `options` | Return unused names, filtered for a supported partial name. An empty list means none remain. `unknown` means discovery is uncertain. |
| `examples` | Return one tested invocation if maintained, otherwise `unknown`. |
| `ask-tool`, `ask`, `ask:QUESTION` | Explain the declaration, selected field, or a few common tasks offline. |

Each response is a TSV row with nine columns in order. The columns are status,
cursor, selection start, exclusive end, field kind, owner, name, complete source,
and information. Coordinates refer to the unescaped source. Decode backslash,
tab, LF and CR as `\\`, `\t`, `\n` and `\r` respectively. Treat each column
as data. A host inserting them into a terminal should escape control characters.

Status is `ok`, `incomplete`, `invalid`, or `refused`. A refused event leaves
source and focus intact. Check each row. Process exit 0 means the session
was handled. Invalid cursor input returns 2. Parsing alone gives no runtime
type, arity or execution guarantee.

## Why the editing view differs from a token dump

The command parser reports its actual words, typed lists, declarations and
statement boundaries. The expression parser records each argument as it
consumes it, before evaluation or grouping by name. Equal-length redirection
masks preserve original offsets. No search for repeated source substrings
is needed. This builds on the [source inspection work](../../benchmarks/grease-design/source-roles.md)
and [ordered evaluation](../../benchmarks/grease-design/effects.md).

The strict parser always runs first. After failure the editor may propose
one value, a partial parameter name or an empty pipeline stage and closing
delimiters in a scratch copy. A fresh parse must confirm the proposed
structure and recognize the filler in its intended role. Offsets map back
to the user buffer. `--tool tokens` remains strict and now also covers typed
command groups. The editor can enter some command substitutions the token
report still cannot print.

### Limits

* Discovery reads earlier top-level `func` and `proc` signatures and treats a
  later observed variable binding or mutation as uncertain. It lists explicit
  names and marks an open name set as `…rest`. Declared names are stricter
  than the inherited proc runtime, which can silently accept some extra keys.
* The builtin subset covers `write` and the named options for `toJson`,
  `toJson8` and `setVar`. Function metadata follows the respective runtime
  checks. A named spread or a dynamic word in flag position can make the
  remaining names unknown. No PATH probes, alias expansion, imports, nested
  scope resolution, dynamic dispatch or arbitrary external flag catalogues.
* One hole and ordinary quote or delimiter recovery cover a subset of
  unfinished Grease. Unsupported buffers can return `invalid` with no
  fields. The editor reparses after each mutation. There is no general
  error-correcting parser, persistent session or natural-language model.
* [The independent observer](../../benchmarks/grease-design/command-fields.mjs)
  takes the new executable followed by optional previous D. It uses Node 20+
  and util-linux `script` for the terminal exercise. The [write comparison](../../benchmarks/grease-design/write-options.mjs)
  takes previous D followed by new D. Both report executable digests. Prefix
  tests check source preservation and byte boundaries, including invalid
  inputs. They do not assert that every prefix is recoverable.
