## our_shell: ysh

#### a syntax error discards the whole logical line and preserves earlier state
$[ENV.SH] --norc -ic r'''
var answer = 'original'
setvar answer = 'discarded'; write -- skipped; )
write -- "$answer:$?:$LINENO"
''' 2>diagnostic
test -s diagnostic
## stdout: original:2:3

#### blank and comment lines do not reset status or numbering between errors
write -- ')' '' '# A comment' ')' 'write -- "next:$?:$LINENO"' 'write -- "after:$?:$LINENO"' > commands
$[ENV.SH] --norc -ic "$(cat commands)"
## STDOUT:
next:2:5
after:0:6
## END

#### an error on the last logical line supplies the final and EXIT trap status
write -- 'trap --add EXIT { write -- "trap:$?" }' 'write -- before' 'write -- skipped; )' '' '# No command follows.' > commands
$[ENV.SH] --norc -ic "$(cat commands)"
## status: 2
## STDOUT:
before
trap:2
## END

#### a malformed compound command discards all its already parsed commands
$[ENV.SH] --norc -ic r'''
if (true) {
  write -- skipped
  write -- also-skipped; )
}
write -- "next:$?:$LINENO"
'''
## stdout: next:2:5

#### an unfinished compound command consumes input up to EOF
$[ENV.SH] --norc -ic r'''
write -- before
if (true) {
  write -- skipped
write -- also-skipped
'''
## status: 2
## stdout: before

#### an unclosed quote at EOF preserves earlier commands
$[ENV.SH] --norc -ic r'''
write -- before
write -- "unclosed
write -- skipped
'''
## status: 2
## stdout: before

#### recovery after a backslash continuation resumes on the next physical line
$[ENV.SH] --norc -ic r'''
write -- skipped; \
)
write -- "next:$?:$LINENO"
'''
## stdout: next:2:3

#### recovery after an unfinished pipeline discards the entire pipeline
$[ENV.SH] --norc -ic r'''
write -- skipped |
)
write -- "next:$?:$LINENO"
'''
## stdout: next:2:3

#### a syntax error on a here-document header leaves unread lines as commands
$[ENV.SH] --norc -ic r'''
cat <<true; )
write -- "unread:$?:$LINENO"
true
write -- "next:$?:$LINENO"
'''
## STDOUT:
unread:2:2
next:0:4
## END

#### an invalid word can be followed by a runtime error and a successful line
$[ENV.SH] --norc -ic r'''
write -- skipped; write -- $
false; write -- also-skipped
write -- "next:$?:$LINENO"
'''
## stdout: next:1:3

#### a malformed procedure leaves unread lines for the interactive parser
$[ENV.SH] --norc -ic r'''
proc broken {
  write -- skipped; )
  write -- "resumed:$?:$LINENO"
}
write -- "next:$?:$LINENO"
'''
## STDOUT:
resumed:2:3
next:2:5
## END

#### a here-document without a terminator consumes input up to EOF
$[ENV.SH] --norc -ic r'''
write -- before
cat <<END
write -- skipped
'''
## status: 2
## stdout: before

#### a missing then consumes through the retained if terminator
$[ENV.SH] --norc -ic r'''
if true
  write -- skipped
fi
write -- "next:$?:$LINENO"
'''
## stdout: next:2:4

#### an unfinished retained if consumes the body through EOF
$[ENV.SH] --norc -ic r'''
if true; then
  write -- skipped
write -- also-skipped
'''
## status: 2
## stdout-json: ""

#### a retained loop without done consumes the body through EOF
$[ENV.SH] --norc -ic r'''
while false; do
  write -- skipped
write -- also-skipped
'''
## status: 2
## stdout-json: ""

#### an unfinished multiline command consumes input up to EOF
$[ENV.SH] --norc -ic r'''
... {
  write -- skipped
write -- also-skipped
'''
## status: 2
## stdout-json: ""
