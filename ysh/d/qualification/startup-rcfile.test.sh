## our_shell: ysh

#### explicit rc file runs after eval and shares main shell state
mkdir -p 'eval files' 'rc files'
write -- r'''
test "$_this_dir" = "$[ENV.TMP]/eval files"
var startup_value = "eval"
write -- "eval:$0:$1:$#:$-"
shift
''' > 'eval files/setup.ysh'
write -- r'''
test "$_this_dir" = "$[ENV.TMP]/rc files"
write -- "rc:$0:$1:$#:$-:$startup_value"
setvar startup_value = "rc"
set +u
shift
''' > 'rc files/setup.ysh'
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --eval 'eval files/setup.ysh' -ic --rcfile 'rc files/setup.ysh' '
  write -- "main:$0:$1:$#:$-:$_this_dir:$startup_value"
  write -- @ARGV
  ' main-label 'one two' middle final
## STDOUT:
eval:eval files/setup.ysh:one two:3:eu
rc:main-label:middle:2:ieu:eval
main:main-label:final:1:ie::rc
one two
middle
final
## END
## stderr-json: ""

#### the last explicit rc path wins
write -- 'write -- skipped-first-file' > first.ysh
write -- 'write -- second-file' > second.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile first.ysh --rcfile second.ysh -i -c 'write -- main'
## STDOUT:
second-file
main
## END

#### an rc file executes under noexec and can turn it off for the main command
write -- 'write -- "rc:$-"' 'set +n' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -n -i --rcfile setup.ysh -c 'write -- "main:$-"'
## STDOUT:
rc:ienu
main:ieu
## END

#### explicit return ends the rc file and sets the last status for the main command
write -- 'write -- entered' 'return 7' 'write -- skipped-tail' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile setup.ysh -c 'write -- "main:$?"'
## STDOUT:
entered
main:7
## END
## stderr-json: ""

#### errexit ends the rc file and sets the last status for the main command
write -- 'write -- entered' 'false' 'write -- skipped-tail' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile setup.ysh -c 'write -- "main:$?"'
## STDOUT:
entered
main:1
## END

#### rc syntax failure preserves previous lines and still enters the main command
write -- 'write -- entered' 'write -- skipped-on-line; ( echo' 'write -- skipped-tail' > broken.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile broken.ysh -c 'write -- "main:$?"' 2> errors
grep -oF -- 'broken.ysh' errors
## STDOUT:
entered
main:0
broken.ysh
## END

#### explicit exit in the rc file bypasses the main command and EXIT trap
write -- 'write -- entered' 'trap --add EXIT { write -- skipped-trap }' 'exit 23' > quit.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile quit.ysh -c 'write -- skipped-main'
## status: 23
## STDOUT:
entered
## END

#### an rc file can install the EXIT trap for the main command
write -- 'trap --add EXIT { write -- "trap:$0:$?" }' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile setup.ysh -c 'write -- "main:$0"; return 7' main-label
## status: 7
## STDOUT:
main:main-label
trap:main-label:7
## END

#### norc suppresses the explicit rc file and leaves eval enabled
write -- 'write -- skipped-rc' > setup.ysh
write -- 'write -- from-eval' > eval.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --norc --rcfile setup.ysh --eval eval.ysh -i -c 'write -- "main:$-"'
## STDOUT:
from-eval
main:ieu
## END
## stderr: ysh warning: --rcfile ignored with --norc

#### noninteractive commands ignore the explicit rc file with or without norc
write -- 'write -- skipped-rc' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh -c 'write -- "first:$-"'
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh --norc -c 'write -- "second:$-"'
## STDOUT:
first:eu
second:eu
## END
## STDERR:
ysh warning: --rcfile ignored in non-interactive shell
ysh warning: --rcfile ignored in non-interactive shell
## END

#### a missing explicit rc path is silently ignored
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] -i --rcfile absent/missing.ysh -c 'write -- entered-main'
## stdout: entered-main
## stderr-json: ""

#### an explicit rc file flag requires a path operand
$[ENV.SH] --rcfile
## status: 2
## stdout-json: ""

#### an attached rc path is rejected during flag parsing
$[ENV.SH] --rcfile=setup.ysh -i -c 'write -- skipped-main'
## status: 2
## stdout-json: ""

#### an rc open failure other than ENOENT aborts startup
write -- 'write -- skipped-rc' > not-a-directory
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile not-a-directory/child -i -c 'write -- skipped-main'
## status: 2
## stdout-json: ""

#### interactive command recovery skips the failed logical line and its here document
write -- 'write -- ready' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh -ic r'''
false; cat <<EOF
echo skipped-here-document
EOF
write -- "next:$?"
'''
## STDOUT:
ready
next:1
## END

#### EXIT uses the last command status after startup and explicit main exit
write -- 'trap --add EXIT { write -- "trap:$?" }' 'return 7' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh -ic 'exit 17'
## status: 17
## stdout: trap:7

#### noexec skips new interactive lines and the EXIT trap still runs
write -- 'trap --add EXIT { write -- "trap:$?" }' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh --ast-format none -ic r'''
set -n; write -- same-line
write -- skipped-next-line
'''
## STDOUT:
same-line
trap:0
## END

#### rc options control diagnostics from subsequent interactive commands
write -- 'shopt --unset verbose_errexit' > setup.ysh
env "HOME=$[ENV.TMP]/config-home" $[ENV.SH] --rcfile setup.ysh -ic r'''
false; write -- skipped-same-line
write -- "next:$?"
'''
## stdout: next:1
## stderr-json: ""
