## compare_shells: osh

#### successful word candidates have exact bytes and empty stderr
compgen -W 'second first first' ''
## STDOUT:
second
first
first
## END
## stderr-json: ""
## status: 0

#### an unmatched word list is silent and returns one
compgen -W 'first second' third
## stdout-json: ""
## stderr-json: ""
## status: 1

#### multiple path matches preserve the producer status before membership sorting
mkdir paths
touch paths/b paths/a
compgen -f paths/ > actual
completion_status=$?
printf 'completion-status=%s\n' "$completion_status"
LC_ALL=C sort actual
## STDOUT:
completion-status=0
paths/a
paths/b
## END
## stderr-json: ""
## status: 0

#### a valid completion substitution executes exactly once
/usr/bin/printf seed > witness
compgen -W '$(printf x >> witness; printf "a b")'
completion_status=$?
printf 'completion-status=%s\n' "$completion_status"
/usr/bin/printf seedx > expected-witness
cmp expected-witness witness
## STDOUT:
a
b
completion-status=0
## END
## stderr-json: ""
## status: 0

#### a valid substitution still executes once when its candidates do not match
/usr/bin/printf seed > witness
compgen -W '$(printf x >> witness; printf "a b")' z
completion_status=$?
printf 'completion-status=%s\n' "$completion_status"
/usr/bin/printf seedx > expected-witness
cmp expected-witness witness
## stdout: completion-status=1
## stderr-json: ""
## status: 0

#### decorations surround a whole filename that ends with a newline
mkdir paths
/usr/bin/printf 'paths/name\n\000' | xargs -0 touch --
compgen -P '[' -S ']' -f paths/
## stdout-json: "[paths/name\n]\n"
## stderr-json: ""
## status: 0

#### filesystem completion preserves an invalid UTF-8 byte
mkdir paths
/usr/bin/printf 'paths/name\377\000' | xargs -0 touch --
compgen -f paths/ > actual
completion_status=$?
printf 'completion-status=%s\n' "$completion_status"
/usr/bin/printf 'paths/name\377\n' > expected
cmp expected actual
## stdout: completion-status=0
## stderr-json: ""
## status: 0

#### an invalid UTF-8 prefix selects the original filename bytes
mkdir paths
/usr/bin/printf 'paths/name\377\000' | xargs -0 touch --
compgen -f $'paths/name\xff' > actual
completion_status=$?
printf 'completion-status=%s\n' "$completion_status"
/usr/bin/printf 'paths/name\377\n' > expected
cmp expected actual
## stdout: completion-status=0
## stderr-json: ""
## status: 0

#### a nonexistent path is silent and returns one
compgen -f absent-directory/no-match
## stdout-json: ""
## stderr-json: ""
## status: 1

#### completion resolves alias chains while preserving the typed command
suggest() {
  COMPREPLY=("$1:$2:$3:${COMP_ARGV[0]}")
}
complete -F suggest printf
alias first='printf' second='first' compound='echo unused; second'
compexport -c 'compound part'
complete -W direct compound
compexport -c 'compound dir'
complete -D -W fallback
compexport -c "'first' fall"
## STDOUT:
"compound printf:part:compound:compound "
"compound direct "
"'first' fallback "
## END
## stderr-json: ""
## status: 0

#### completion does not evaluate alias bodies
alias dynamic='$(printf unexpected > witness; printf echo)'
complete -D -W fallback
compexport -c 'dynamic fall'
test ! -e witness
## stdout: "dynamic fallback "
## stderr-json: ""
## status: 0

#### tilde and explicit user actions enumerate the current account
account=$(id -un)
compgen -A user -- "$account" | grep -Fxq -- "$account"
printf 'named-action=%s\n' "$?"
compgen -u -- "$account" | grep -Fxq -- "$account"
printf 'short-action=%s\n' "$?"
compexport -c "echo ~$account" | grep -Fxq -- "\"echo ~$account/\""
printf 'tilde=%s\n' "$?"
## STDOUT:
named-action=0
short-action=0
tilde=0
## END
## stderr-json: ""
## status: 0
