## our_shell: ysh

#### redirected stdin runs in the interactive shell with its own arguments
write -- 'var value = 42' 'write -- "$0:$#:$1:$value:$-:$LINENO"' > commands
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i input-label hello < commands
## STDOUT:
input-label:1:hello:42:ieu:2
^D
## END

#### a command executes before the pipe reaches EOF
env "HOME=$[ENV.TMP]/home" python3 -c r'''
import select
import subprocess
import sys

with subprocess.Popen([sys.argv[1], '--norc', '-i'], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
    try:
        child.stdin.write(b'write -- ready\n')
        child.stdin.flush()
        if not select.select([child.stdout], [], [], 2)[0]:
            raise AssertionError('interactive shell waited for EOF before executing')
        assert child.stdout.readline() == b'ready\n'
        remaining, _ = child.communicate(b'write -- done\n', timeout=1)
        assert child.returncode == 0
        assert remaining == b'done\n^D\n', remaining
    finally:
        if child.poll() is None:
            child.kill()
''' $[ENV.SH]
## stdout-json: ""

#### multiline commands collect a block and a quoted word from stdin
write -- 'if (true) {' '  write -- "line one' 'line two"' '}' 'write -- "next:$?:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
line one
line two
next:0:5
^D
## END

#### a here-document body is collected before running the next command
write -- 'cat <<END' 'body' 'END' 'write -- "next:$?:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
body
next:0:4
^D
## END

#### syntax and runtime failures both allow recovery on the next line
write -- 'write -- skipped; )' 'write -- "after-syntax:$?:$LINENO"' 'false; write -- skipped' 'write -- "after-runtime:$?:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i 2>diagnostic
test -s diagnostic
## STDOUT:
after-syntax:2:2
after-runtime:1:4
^D
## END

#### EOF after a syntax error returns its status and runs the EXIT trap
write -- 'trap --add EXIT { write -- "exit:$?" }' ')' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## status: 2
## STDOUT:
^D
exit:2
## END

#### an incomplete block reports syntax failure at EOF without running its body
write -- 'write -- before' 'if (true) {' '  write -- skipped' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## status: 2
## STDOUT:
before
^D
^D
## END

#### the default rc file initializes state before interactive stdin
mkdir -p home/.config/oils
write -- 'var interactive_value = "from rc"' 'write -- "rc:$-"' 'return 7' > home/.config/oils/yshrc
write -- 'write -- "input:$?:$interactive_value"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] -i
## STDOUT:
rc:ieu
input:7:from rc
^D
## END

#### exit from stdin runs the EXIT trap without reaching EOF
write -- 'trap --add EXIT { write -- "ran trap" }' 'write -- before' 'exit 5' 'write -- skipped' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## status: 5
## STDOUT:
before
ran trap
## END

#### exit from a startup file prevents stdin execution and EXIT traps
write -- 'trap --add EXIT { write -- skipped-trap }' 'write -- startup' 'exit 23' > startup.ysh
write -- 'write -- skipped-input' > commands
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcfile startup.ysh -i < commands
## status: 23
## stdout: startup

#### raw triple-quoted words keep their continuation lines in the same command
write -- "write -- r'''" 'first line' 'write -- literal second line' "'''" 'write -- "next:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
first line
write -- literal second line

next:5
^D
## END

#### a builtin can consume bytes from the interactive input descriptor
env "HOME=$[ENV.TMP]/home" python3 -c r'''
from pathlib import Path
import subprocess
import sys
import time

with subprocess.Popen([sys.argv[1], '--norc', '-i'], stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
    try:
        child.stdin.write(b'write -- ready > ready; read --raw-line; write -- "accepted:$_reply"\n')
        child.stdin.flush()
        deadline = time.monotonic() + 1.5
        while not Path('ready').exists():
            if time.monotonic() >= deadline:
                raise AssertionError('interactive command did not start')
            time.sleep(0.01)
        stdout, _ = child.communicate(b'data for the builtin\nwrite -- "next:$LINENO"\n', timeout=1)
        assert child.returncode == 0
        assert stdout == b'accepted:data for the builtin\nnext:2\n^D\n', stdout
    finally:
        if child.poll() is None:
            child.kill()
''' $[ENV.SH]
## stdout-json: ""

#### primary and continuation prompts use separate renderings
write -- 'if (true) {' '  write -- ready' '}' |
  env 'PS1=prompt-\s ' "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
ready
^D
## END
## stderr-json: "ysh prompt-ysh > > ysh prompt-ysh "

#### an invalid blank continuation line leaves the next command unread
write -- '... write -- skipped' '  also-skipped' '' 'write -- "next:$?:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
next:2:4
^D
## END

#### an unquoted braced word can continue onto another physical line
write -- 'write -- ${missing:-first' 'second}' 'write -- "next:$LINENO"' |
  env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -i
## STDOUT:
first
second
next:3
^D
## END
