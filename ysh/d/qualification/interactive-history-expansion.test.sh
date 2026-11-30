## our_shell: ysh

#### bang bang executes the previous command and records its expanded text
write -- 'write -- repeated' '!!' 'history 2' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
cat session.history
## STDOUT:
repeated
! write -- repeated

repeated
    1  write -- repeated
    2  history 2
^D
write -- repeated
history 2
## END

#### numbered and relative history entries include the loaded history
write -- 'write -- first' 'write -- second' > session.history
write -- '!1' '!-2' '!-1' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
## STDOUT:
! write -- first

first
! write -- second

second
! write -- second

second
    1  write -- first
    2  write -- second
    3  write -- first
    4  write -- second
    5  history
^D
## END

#### prefix and substring history searches pick the newest matching entry
write -- 'echo initial' 'write -- needle' 'write -- latest-needle' 'echo recent' '!write' '!?needle' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
initial
needle
latest-needle
recent
! write -- latest-needle

latest-needle
! write -- latest-needle

latest-needle
^D
## END

#### single quotes, escapes, and comments protect literal history syntax
write -- 'write -- before' "write -- '!! !99'" 'write -- \!\!' 'write -- after # !99' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
before
!! !99
!!
after
^D
## END

#### bang bang expands inside a double-quoted word
write -- 'write -- original' 'write -- "!!"' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
original
! write -- "write -- original"

write -- original
^D
## END

#### a missed lookup preserves status and leaves the rejected line out of history
write -- 'false' '!99' 'write -- "status=$?"' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
history: !99: not found
status=1
    1  false
    2  write -- "status=$?"
    3  history
^D
## END

#### an empty history or an interactive command string leaves bang bang literal
write -- 'write -- !!' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
write -- 'write -- previous' > session.history
env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -ic 'write -- !!'
cat session.history
## STDOUT:
!!
^D
!!
write -- previous
## END

#### a missed lookup abandons a pending multiline command before reading again
write -- 'write -- before' 'if (true) {' '!99' 'write -- "resumed:$?:$LINENO"' '}' 'write -- "last:$?:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
before
history: !99: not found
resumed:0:3
last:2:5
^D
## END

#### a line with several lookups expands as a unit
write -- 'write -- first' 'write -- second' '!1; !2' '!1; !99' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
first
second
! write -- first; write -- second

first
second
history: !99: not found
    1  write -- first
    2  write -- second
    3  write -- first; write -- second
    4  history
^D
## END

#### selectors preserve quotes and use the same previous entry throughout a line
write -- "echo 'first word'   \"last word\"" > session.history
write -- 'echo !^ :: !$ :: !*' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
## STDOUT:
! echo 'first word' :: "last word" :: 'first word'   "last word"

first word :: last word :: first word last word
^D
## END

#### selectors use the final simple command and skip its prefix assignments and redirect operands
write -- "echo earlier | NAME=ignored echo 'retained word' > skipped tail > trailing" > session.history
write -- 'echo !^ :: !$' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
test ! -e skipped
test ! -e trailing
## STDOUT:
! echo 'retained word' :: tail

retained word :: tail
^D
## END

#### the all-arguments selector preserves intervening source bytes
write -- 'echo first > skipped   last' > session.history
write -- 'echo "!*"' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
test ! -e skipped
## STDOUT:
! echo "first > skipped   last"

first > skipped   last
^D
## END

#### selecting a saved substitution parses it without running it
write -- 'echo $(touch executed; echo marker) tail' > session.history
write -- 'if (false) { echo !^ }' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
test ! -e executed
## STDOUT:
! if (false) { echo $(touch executed; echo marker) }

^D
## END

#### a previous compound command contributes the last simple command in its body
write -- 'if (true) { echo early; echo first last }' > session.history
write -- 'echo !*' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
## STDOUT:
! echo first last

first last
^D
## END

#### missing arguments reject the line without executing it or changing status
write -- 'false' 'echo should-not-run; echo !^' 'echo !*' 'echo status=$?' 'history 2' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
history: No first word in 'false'
history: Couldn't find words in 'false'
status=1
    2  echo status=$?
    3  history 2
^D
## END

#### the last-word selector accepts the command name but rejects a pure assignment
write -- 'NAME=ignored' 'echo !$' 'echo' 'echo !$' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
## STDOUT:
history: No last word in 'NAME=ignored'

! echo echo

echo
^D
## END
