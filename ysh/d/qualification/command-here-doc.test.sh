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
