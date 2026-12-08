## our_shell: ysh

#### syntax characters in a here-document body do not close a quoted capture

write -- "pre$(# ) in a comment before the header
cat <<'END'
body ) " tail ' { $(
END
)post"

## stdout: prebody ) " tail ' { $(post
## stderr-json: ""

#### nested quoted and unquoted captures skip literal here-document bodies

write -- "top$(write -- "inner$(cat <<'END'
quoted ) "
END
)end")done"
write -- "top$(write -- $(cat <<'END'
unquoted ) '
END
))done"

## STDOUT:
topinnerquoted ) "enddone
topunquoted ) 'done
## END
## stderr-json: ""

#### queued here-documents in a capture keep their own terminators and tab rules

write -- "pre$( { cat <&3; cat <&4; } 3<<'ONE' 4<<-'TWO'
first ) "
ONE
	second ( '
	TWO
)post"

## STDOUT:
prefirst ) "
second ( 'post
## END
## stderr-json: ""

#### triple-quoted word indentation leaves the captured here-document bytes intact

write -- """
  pre$(cat <<'END'
  body ) " tail
END
  )post
  """

## stdout-json: "pre  body ) \" tailpost\n\n"
## stderr-json: ""

#### an interactive quoted capture reads the whole here-document and resumes

"$[ENV.SH]" -i --norc 2>diagnostic <<'INPUT'
write -- "pre$(cat <<'END'
body ) " tail ' { $(
END
)post"
write -- resumed
exit
INPUT

## STDOUT:
prebody ) " tail ' { $(post
resumed
## END
## stderr-json: ""

#### the shell scanner still rejects a here-document read in a quoted expression

var output = "$(cat <<'END'
body ) "
END
)"
write -- "$output"

## stdout-json: ""
## status: 2

#### a quoted capture accepts trailing spaces, tabs, and carriage returns on its delimiter

printf '%b' 'write -- "pre$(cat <<END\nbody ) " tail\nEND \t\r\n)post"\nwrite -- resumed\n' | $[ENV.SH]

## stdout-json: "prebody ) \" tailpost\nresumed\n"
## stderr-json: ""

#### tab stripping and delimiter matching preserve non-terminator body bytes

printf '%b' 'cat <<-END\n\tbody \r\n\t END\t \n\tEND extra\t \n\tEND \t\nwrite -- resumed\n' | $[ENV.SH]

## stdout-json: "body \r\n END\t \nEND extra\t \nresumed\n"
## stderr-json: ""

#### a delimiter at EOF accepts trailing whitespace without a final newline

printf '%b' 'cat <<END\nbody\nEND \t' | $[ENV.SH]

## stdout: body
## stderr-json: ""

#### an escaped newline continues the header but a comment backslash does not

printf '%b' \
  'cat <<END \\\n# still header\ncontinued body\nEND\n' \
  'cat <<END # literal backslash \\\ncomment body\nEND\n' \
  'write -- resumed\n' | $[ENV.SH]

## STDOUT:
continued body
comment body
resumed
## END
## stderr-json: ""

#### queued documents start after the continued header and stay in order

$[ENV.SH] <<'SOURCE'
{ cat <&3; cat <&4; } 3<<'ONE' \
4<<'TWO'
first
ONE
second
TWO
cat <<'ONE'; \
cat <<'TWO'
third
ONE
fourth
TWO
write -- resumed
SOURCE

## STDOUT:
first
second
third
fourth
resumed
## END
## stderr-json: ""

#### newlines in quoted command arguments cannot start or end a here-document

$[ENV.SH] <<'SOURCE'
<<'END' write -- 'header one
END
header two'
body
END
write -- "pre$(<<'END' write -- "quoted one
END
quoted two"
body
END
)post"
write -- resumed
SOURCE

## STDOUT:
header one
END
header two
prequoted one
END
quoted twopost
resumed
## END
## stderr-json: ""

#### a quoted inner capture reads its body before the outer header ends

$[ENV.SH] <<'SOURCE'
cat <<'OUTER'; write -- "$(cat <<'INNER'
inner ) "
INNER
)"
outer
OUTER
write -- resumed
SOURCE

## STDOUT:
outer
inner ) "
resumed
## END
## stderr-json: ""

#### interactive input waits for the complete header before reading the body

printf '%b' \
  'cat <<END \\\n# still header\ncontinued body\nEND\n' \
  '<<END write -- "header one\nEND\nheader two"\nbody\nEND\n' \
  'write -- resumed\nexit\n' |
  $[ENV.SH] --norc -i 2>diagnostic

## STDOUT:
continued body
header one
END
header two
resumed
## END
## stderr-json: ""

#### an unquoted substitution can reuse the outer document's delimiter

$[ENV.SH] <<'SOURCE'
cat <<'END'; write -- $(write -- once >&2; cat <<'END'
inner ) "
END
)
outer
END
write -- resumed
SOURCE

## STDOUT:
outer
inner ) "
resumed
## END
## stderr: once

#### a substitution in the redirected command keeps both readers separate

$[ENV.SH] <<'SOURCE'
proc show (value) {
  cat
  write -- "$value"
}
show <<'OUTER' $(cat <<'INNER'
inner
INNER
)
outer
OUTER
write -- resumed
SOURCE

## STDOUT:
outer
inner
resumed
## END
## stderr-json: ""

#### a split substitution leaves the queued outer documents in order

$[ENV.SH] <<'SOURCE'
{ cat <&3; cat <&4; } 3<<'ONE' 4<<'TWO'; write -- @(cat <<'INNER'
one
two words
INNER
)
first
ONE
second
TWO
write -- resumed
SOURCE

## STDOUT:
first
second
one
two words
resumed
## END
## stderr-json: ""

#### interactive input keeps inner delimiter lookalikes in the inner body

$[ENV.SH] --norc -i 2>diagnostic <<'SOURCE'
cat <<'OUTER'; write -- $(cat <<'INNER'
OUTER
)
INNER
)
outer
OUTER
write -- resumed
exit
SOURCE

## STDOUT:
outer
OUTER
)
resumed
## END
## stderr-json: ""

#### arithmetic, extglobs, and an unread inner document keep their own syntax

$[ENV.SH] +O no_parse_sh_arith +O parse_at +O no_parse_bare_word <<'SOURCE'
cat <<OUTER; write -- $((1 << 2))
arithmetic
OUTER
cat <<OUTER; case two in @(one|two)) write -- pattern ;; esac
extglob
OUTER
cat <<OUTER; write -- pre$(cat <<IGNORED )post
unread
OUTER
write -- resumed
SOURCE

## STDOUT:
arithmetic
4
extglob
pattern
unread
prepost
resumed
## END
## stderr-json: ""

#### a continued delimiter keeps the quote rules of the surrounding word

$[ENV.SH] <<'SOURCE'
var value = 'expanded'
cat <<EN\
D
$value
END
cat <<"EN\
D"
$value
END
cat <<\
END
$value
END
write -- resumed
SOURCE

## STDOUT:
expanded
$value
expanded
resumed
## END
## stderr-json: ""

#### interactive input waits for a continued delimiter

$[ENV.SH] --norc -i 2>diagnostic <<'SOURCE'
var value = 'expanded'
cat <<EN\
D
$value
END
write -- resumed
exit
SOURCE

## STDOUT:
expanded
resumed
## END
## stderr-json: ""

#### an arithmetic newline cannot start a queued here-document

$[ENV.SH] +O no_parse_sh_arith <<'SOURCE'
cat <<'END'; write -- $((1 <<
2))
outer
END
write -- "$(cat <<'END'; write -- $((1 <<
2))
inner
END
)"
write -- resumed
SOURCE

## STDOUT:
outer
4
inner
4
resumed
## END
## stderr-json: ""

#### arithmetic in a redirected command preserves its pending document

$[ENV.SH] +O no_parse_sh_arith <<'SOURCE'
proc show (value) {
  cat
  write -- "$value"
}
show <<'END' $((1 <<
2))
body
END
SOURCE

# Encode the unread redirect so the source highlighter can read the fixture.
printf '%b' 'proc show (value) { cat; write -- "$value" }\nwrite -- "$(show \x3c\x3c\x27IGNORED\x27 $((1 \x3c\x3c\n2)))"\nwrite -- resumed\n' | $[ENV.SH] +O no_parse_sh_arith

## STDOUT:
body
4
4
resumed
## END
## stderr-json: ""

#### disabled arithmetic rejects a redirected command before it can print

cat <<'END' $((1 <<
2))
body
END

## stdout-json: ""
## status: 2

#### a comment after a continued redirect cannot supply its delimiter

printf '%b' 'cat \x3c\x3c\\\n#END\nbody\n#END\n' | $[ENV.SH]

## stdout-json: ""
## status: 2
