## our_shell: ysh

#### an existing history file is loaded before stdin and saved at EOF
write -- 'write -- seeded' > session.history
write -- 'write -- live' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
cat session.history
## STDOUT:
live
    1  write -- seeded
    2  write -- live
    3  history
^D
write -- seeded
write -- live
history
## END

#### the default YSH history path is relative to the startup home
mkdir -p home/.local/share/oils
write -- 'write -- default-path' |
  env -u YSH_HISTFILE "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
cat home/.local/share/oils/ysh_history
## STDOUT:
default-path
^D
write -- default-path
## END

#### blank input and consecutive duplicates are omitted without dropping comments
write -- 'write -- repeated   ' 'write -- repeated   ' '' '   ' 'write -- repeated   ' '# a comment' 'write -- repeated   ' 'history 2' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
sed 's/^# /comment: /' session.history
## STDOUT:
repeated
repeated
repeated
repeated
    3  write -- repeated
    4  history 2
^D
write -- repeated
comment: a comment
write -- repeated
history 2
## END

#### history clear removes loaded rows and the command that clears them
write -- 'write -- seeded' > session.history
write -- 'write -- before-clear' 'history -c' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
cat session.history
## STDOUT:
before-clear
    1  history
^D
history
## END

#### the rc file can select which history to load without recording startup code
write -- 'write -- ignored-history' > ignored.history
write -- 'write -- chosen-history' > chosen.history
write -- 'setglobal ENV.YSH_HISTFILE = "chosen.history"' 'write -- from-rc' > rc.ysh
write -- 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=ignored.history $[ENV.SH] --rcfile rc.ysh -i
cat chosen.history ignored.history
## STDOUT:
from-rc
    1  write -- chosen-history
    2  history
^D
write -- chosen-history
history
write -- ignored-history
## END

#### an empty history filename leaves the session history in memory
mkdir -p home/.local/share/oils
write -- 'write -- in-memory' 'history' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE= $[ENV.SH] --norc -i
test ! -e home/.local/share/oils/ysh_history
## STDOUT:
in-memory
    1  write -- in-memory
    2  history
^D
## END

#### recording preserves multiline input as distinct physical lines
write -- 'if (true) {' '  write -- body   ' '}' 'history 2' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
cat session.history
## STDOUT:
body
    3  }
    4  history 2
^D
if (true) {
  write -- body
}
history 2
## END

#### syntax errors and an explicit exit are recorded
write -- 'write -- live' ')' 'exit 7' > commands
env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i < commands || write -- "status:$?"
cat session.history
## STDOUT:
live
status:7
write -- live
)
exit 7
## END

#### history can delete a record and write and read the current snapshot
write -- 'write -- seeded' > session.history
write -- 'history -d 1' 'history -a' 'history -r' 'history 3' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -i
cat session.history
## STDOUT:
    4  history -d 1
    5  history -a
    6  history 3
^D
history -d 1
history -a
history -r
history -d 1
history -a
history 3
## END

#### the EXIT trap can change the history file used at shutdown
write -- 'write -- seeded' > original.history
write -- 'trap --add EXIT { setglobal ENV.YSH_HISTFILE = "after.history" }' 'exit 0' |
  env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=original.history $[ENV.SH] --norc -i
cat original.history after.history
## STDOUT:
write -- seeded
write -- seeded
trap --add EXIT { setglobal ENV.YSH_HISTFILE = "after.history" }
exit 0
## END

#### an interactive command string can list loaded history without becoming a record
write -- 'write -- seeded' > session.history
env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] --norc -ic 'history'
cat session.history
## STDOUT:
    1  write -- seeded
write -- seeded
## END

#### batch history cannot replace the configured interactive file
write -- 'write -- seeded' > session.history
env "HOME=$[ENV.TMP]/home" YSH_HISTFILE=session.history $[ENV.SH] -c 'history -a' 2>batch.stderr || write -- "status:$?"
cat session.history
## STDOUT:
status:1
write -- seeded
## END
