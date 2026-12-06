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
