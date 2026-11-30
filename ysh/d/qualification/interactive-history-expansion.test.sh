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
