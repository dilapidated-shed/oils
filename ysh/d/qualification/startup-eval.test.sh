## our_shell: ysh

#### startup files share state and positional arguments with the command
write -- 'write -- "first:$0:$1:$#"' 'var startup_value = "shared"' 'shift' > 'one file.ysh'
write -- 'write -- "second:$0:$1:$#:$startup_value"' > two.ysh
$[ENV.SH] --eval 'one file.ysh' --eval two.ysh -c '
  write -- "main:$0:$1:$#:$startup_value"
  write -- @ARGV
  ' main-label 'one two' remainder
## STDOUT:
first:one file.ysh:one two:2
second:two.ysh:remainder:1:shared
main:main-label:remainder:1:shared
one two
remainder
## END

#### startup can create the main input before it is opened
write -- r'''
write -- 'write -- "main:$0:$1"' > created.ysh
write -- "startup:$0"
''' > create.ysh
$[ENV.SH] --eval create.ysh created.ysh argument
## STDOUT:
startup:create.ysh
main:created.ysh:argument
## END

#### startup parsing preserves effects from earlier logical lines
write -- 'write -- before' 'write -- skipped-on-line; ( echo' > bad.ysh
write -- 'write -- skipped-file' > skipped.ysh
$[ENV.SH] --eval bad.ysh --eval skipped.ysh -c 'write -- skipped-main'
## status: 1
## STDOUT:
before
## END

#### explicit exit during startup preserves status and bypasses EXIT
write -- r'''
trap --add EXIT { write -- 'unexpected EXIT' }
write -- before-exit
exit 23
''' > exit.ysh
$[ENV.SH] --eval exit.ysh -c 'write -- skipped-main'
## status: 23
## STDOUT:
before-exit
## END

#### successful startup installs an EXIT trap for the main program
write -- 'trap --add EXIT { write -- "trap:$0:$?" }' > trap.ysh
$[ENV.SH] --eval trap.ysh -c 'write -- "main:$0"; return 7' main-label
## status: 7
## STDOUT:
main:main-label
trap:main-label:7
## END

#### startup runs under noexec and can change whether the main program runs
write -- 'write -- "initial:$-"' > startup.ysh
$[ENV.SH] -n --ast-format none --eval startup.ysh -c 'write -- skipped-main'
write -- 'write -- "initial:$-"' 'set +n' 'write -- "changed:$-"' > startup.ysh
$[ENV.SH] -n --ast-format none --eval startup.ysh -c 'write -- entered-main'
## STDOUT:
initial:enu
initial:enu
changed:eu
entered-main
## END

#### with errexit disabled, a file-local return carries status to the next file
write -- 'write -- entered' 'return 7' 'write -- skipped-file-tail' > return.ysh
write -- 'write -- "seen:$?"' > next.ysh
$[ENV.SH] --eval return.ysh -e +e --eval next.ysh -c 'write -- "main:$?"'
## STDOUT:
entered
seen:7
main:0
## END

#### startup can consume stdin before the main shell reads its program
write -- 'read --raw-line' 'write -- "startup:$_reply"' > consume.ysh
write -- 'for startup only' 'write -- from-main' | $[ENV.SH] --eval consume.ysh
## STDOUT:
startup:for startup only
from-main
## END

#### nounset terminates startup even with errexit disabled
write -- 'trap --add EXIT { write -- skipped-trap }' 'write -- entered' 'write -- "$undefined_startup_var"' > missing.ysh
write -- 'write -- skipped-file' > skipped.ysh
$[ENV.SH] +e --eval missing.ysh --eval skipped.ysh -c 'write -- skipped-main'
## status: 1
## STDOUT:
entered
## END

#### startup flags may follow -c before its command text
write -- 'write -- "startup:$0"' > setup.ysh
$[ENV.SH] -c --eval setup.ysh 'write -- "main:$0:$1"' --eval literal-argument
## STDOUT:
startup:setup.ysh
main:--eval:literal-argument
## END

#### an empty startup file succeeds and preserves the last command status
write -- false > failure.ysh
write -n '' > empty.ysh
$[ENV.SH] +e --eval failure.ysh --eval empty.ysh -c 'write -- "seen:$?"'
## STDOUT:
seen:1
## END
