## our_shell: ysh

#### a scalar command substitution cannot read a here-document body

var output = $(cat <<'END'
payload
END
)
write -- "$output"

## stdout-json: ""
## status: 2

#### a split command substitution cannot read a tab-stripped here document

var words = @(cat <<-'END'
	payload
	END
)
write -- @words

## stdout-json: ""
## status: 2

#### a command closure cannot read a here document even if it is never evaluated

var command = ^(cat <<'END'
payload
END
)
write -- unreachable

## stdout-json: ""
## status: 2

#### the expression restriction follows a nested command word

var output = $(write -- $(cat <<'END'
payload ) with an unmatched parenthesis
END
))
write -- "$output"

## stdout-json: ""
## status: 2

#### the expression restriction follows a double-quoted command word

var output = $(write -- "$(cat <<'END'
payload
END
)")
write -- "$output"

## stdout-json: ""
## status: 2

#### a quoted expression also forbids here-document reads in its substitution

var output = "$(cat <<'END'
payload
END
)"
write -- "$output"

## stdout-json: ""
## status: 2

#### a compound command in an expression cannot read a here document

var output = $(if (true) {
  cat <<'END' | cat
payload
END
})
write -- "$output"

## stdout-json: ""
## status: 2

#### a shell word substitution can read a here-document body

write -- $(cat <<'END'
payload
END
)

## stdout: payload
## stderr-json: ""

#### shifts and quoted or commented redirect spellings remain valid in expressions

var output = $(
  var bits = 1 << 3
  write -- $[str(bits)] '<<' '<<-' # <<END
)
write -- "$output"

## STDOUT:
8
<<
<<-
## END
## stderr-json: ""

#### an interactive prompt rejects a quoted header before reading the next command

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
var output = $(write -- "$(cat <<END
write -- resumed
var nested = $(write -- "$(write -- "$(cat <<END
write -- resumed-nested
exit
INPUT
grep -Fq "Here docs aren't allowed in expressions" diagnostic

## STDOUT:
resumed
resumed-nested
## END
## stderr-json: ""
