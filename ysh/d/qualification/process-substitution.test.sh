## our_shell: ysh

#### input substitutions are readable as arguments and redirect targets

cat <(write -- alpha) <(write -- beta)
cat < <(write -- stdin)

## STDOUT:
alpha
beta
stdin
## END
## stderr-json: ""

#### output substitutions receive data from builtins and external commands

sh -c 'printf "%s\n" arg-out > "$1"' sh >(tr a-z A-Z)
write -- shell-output > >(tr a-z A-Z)
/usr/bin/printf '%s\n' external-output > >(tr a-z A-Z)
write -- resumed

## STDOUT:
ARG-OUT
SHELL-OUTPUT
EXTERNAL-OUTPUT
resumed
## END
## stderr-json: ""

#### each substitution streams more than a pipe buffer

wc -c < <(head -c 262144 /dev/zero)
head -c 262144 /dev/zero > >(wc -c)
write -- resumed

## STDOUT:
262144
262144
resumed
## END
## stderr-json: ""

#### a process substitution keeps its here-document and nested command boundaries

cat <(cat <<'END'
body ) " tail
END
)
write -- pre$(cat <(write -- inner))post
cat <(write -- first second) | tr a-z A-Z
proc from-path (path) { cat <(cat "$path") }
from-path <(write -- ancestor)

## STDOUT:
body ) " tail
preinnerpost
FIRST
SECOND
ancestor
## END
## stderr-json: ""

#### process substitution status preserves order and the command failure takes precedence

shopt --unset errexit process_sub_fail
cat <(write -- one; exit 2) <(write -- two; exit 3)
write -- status=$? @_process_sub_status
shopt --set process_sub_fail
cat <(write -- three; exit 5) <(write -- four; exit 7)
write -- status=$? @_process_sub_status
write -- five > >(cat; exit 9)
write -- status=$? @_process_sub_status
/usr/bin/false <(exit 8)
write -- status=$? @_process_sub_status
cat <(exit 3) < <(exit 5)
write -- status=$? @_process_sub_status

## STDOUT:
one
two
status=0
2
3
three
four
status=7
5
7
five
status=9
9
status=1
8
status=5
3
5
## END
## stderr-json: ""

#### a failed substitution triggers errexit when process_sub_fail is set

shopt --set process_sub_fail errexit
cat <(write -- before; exit 4)
write -- skipped

## stdout: before
## status: 4

#### quoting keeps process substitution punctuation literal

write -- '<(write -- NEVER)' ">(write -- NEVER)"

## STDOUT:
<(write -- NEVER)
>(write -- NEVER)
## END
## stderr-json: ""

#### parse-only mode does not start process substitutions

$[ENV.SH] --ast-format none -n -c 'cat <(write -- started > input-marker); write -- started > >(cat > output-marker)' 2>/dev/null
test ! -e input-marker
test ! -e output-marker

## stdout-json: ""
## stderr-json: ""

#### parse-only mode validates the substitution body

$[ENV.SH] --ast-format none -n -c 'cat <(write -- >)'

## stdout-json: ""
## status: 2

#### a syntax error in the body is diagnosed before the child can run

shopt --unset errexit
$[ENV.SH] -c 'cat <(touch malformed-marker; var x = )' 2>/dev/null
write -- status=$?
test ! -e malformed-marker

## stdout: status=2
## stderr-json: ""

#### disabled process substitutions fail before starting their children

shopt --unset _allow_process_sub
cat <(write -- NEVER)

## stdout-json: ""
## status: 1

#### completed substitutions release descriptors and reap their children

var before = $(ls -1 "/proc/$$/fd" | wc -l)
for i in (0 ..< 16) {
  cat <(write -- data) > >(cat > /dev/null)
}
var after = $(ls -1 "/proc/$$/fd" | wc -l)
assert [before === after]
# The probe itself must be the only direct child left.
sh -c 'set -- $(ps --ppid "$1" -o pid=); test "$#" -eq 1 && test "$1" -eq "$$"' sh "$$"
write -- released

## stdout: released
## stderr-json: ""

#### physical standard descriptors follow the substitution's own pipes

cat <(write -- abc > /dev/fd/1) | tr a-z A-Z
printf '%s\n' different | $[ENV.SH] -c 'write -- abc > >(cat < /dev/fd/0)'

## STDOUT:
ABC
abc
## END
## stderr-json: ""

#### parameter defaults and alternates start only the selected substitutions

var present = 'present'
cat ${proc_sub_unused:-<(printf '%s\n' default)}
cat ${present:+<(printf '%s\n' alternate)}
write -- ${present:-<(touch unused-child)}
write -- X${proc_sub_unused:+<(touch unused-child)}Y
test ! -e unused-child

## STDOUT:
default
alternate
present
XY
## END
## stderr-json: ""

#### a parameter default can provide the path for an output redirection

printf '%s\n' abc > ${proc_sub_unused:->(tr a-z A-Z)}

## stdout: ABC
## stderr-json: ""

#### a parameter assignment keeps the path available to later substitutions

proc load (unused, path) {
  cat "$path"
}
load ${saved_descriptor:=<(printf '%s\n' shared)} <(cat "$saved_descriptor")

## stdout: shared
## stderr-json: ""

#### double-quoted defaults and escaped openers preserve literal text

write -- "${proc_sub_unused:-<(touch quoted-child)}"
write -- "${proc_sub_unused:-<(printf 'x)}"
write -- ${proc_sub_unused:-\<(escaped-child\)}
test ! -e quoted-child

## STDOUT:
<(touch quoted-child)
<(printf 'x)
<(escaped-child)
## END
## stderr-json: ""

#### pattern removal and replacement still expand process substitutions inside double quotes

var selected = 'word'
write -- "${selected#<(touch pattern-child)}"
test -e pattern-child
cat "${selected/word/<(printf '%s\n' replacement)}"

## STDOUT:
word
replacement
## END
## stderr-json: ""

#### parameter boundaries respect comments and here-documents in substituted commands

cat ${proc_sub_unused:-<(cat <<'PROC_EOF' # } )
} )
PROC_EOF
)}
var selected = 'word'
cat "${selected/word/<(cat <<'PROC_EOF'
quoted } )
PROC_EOF
)}"
cat "${proc_sub_unused:-"${selected/word/<(cat <<'PROC_EOF'
nested " } )
PROC_EOF
)}"}"

## STDOUT:
} )
quoted } )
nested " } )
## END
## stderr-json: ""

#### malformed unselected process substitutions fail parsing without side effects

shopt --unset errexit
$[ENV.SH] -c 'var found = "found"; write -- ${found:-<(touch malformed-marker; var bad = )}' 2>/dev/null
write -- status=$?
test ! -e malformed-marker

## stdout: status=2
## stderr-json: ""
