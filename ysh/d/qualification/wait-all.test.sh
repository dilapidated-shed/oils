## our_shell: ysh

#### wait --all counts the failure of an earlier pipeline stage
shopt -u no_parse_osh
{ exit 17 } | cat >/dev/null &
if wait --all { write -- 'all=0' } else { write -- "all=$?" }
## stdout: all=1
## stderr-json: ""
## status: 0

#### wait --all counts an earlier stage that exits after the final stage
shopt -u no_parse_osh
mkfifo release
{ cat < release >/dev/null; exit 17 } | true &
var tail = $!
fork {
  # The final stage disappears only after the parent reaps its exit.
  while /bin/kill -0 "$tail" 2>/dev/null { sleep 0.01 }
  write -- release > release
}
if wait --all { write -- 'all=0' } else { write -- "all=$?" }
## stdout: all=1
## stderr-json: ""
## status: 0

#### wait --all still waits for peers after a failure, and plain wait returns zero
shopt -u no_parse_osh
{ exit 17 } | cat >/dev/null &
fork { sleep 0.05; write -- peer > witness }
if wait --all { write -- 'all=0' } else { write -- "all=$?" }
cat witness
{ exit 17 } | cat >/dev/null &
wait
write -- "plain=$?"
## STDOUT:
all=1
peer
plain=0
## END
## stderr-json: ""
## status: 0

#### waiting for an explicit PID or jobspec returns the last stage's status
shopt -u no_parse_osh
{ exit 17 } | true &
if wait --all $! { write -- 'pid=0' } else { write -- "pid=$?" }
{ exit 17 } | { exit 11 } &
if wait --all %+ { write -- 'job=0' } else { write -- "job=$?" }
wait --all
write -- "remaining=$?"
## STDOUT:
pid=0
job=11
remaining=0
## END
## stderr-json: ""
## status: 0

#### wait --all ignores a failing stage already reaped by wait -n
shopt -u no_parse_osh
mkfifo release
{ exit 17 } | cat < release >/dev/null &
jobs -p > leader
var leader = $(cat leader)
fork {
  # wait -n must reap the first stage before this peer can exit.
  while /bin/kill -0 "$leader" 2>/dev/null { sleep 0.01 }
  exit 7
}
if wait -n { write -- 'next=0' } else { write -- "next=$?" }
write -- release > release
if wait --all { write -- 'all=0' } else { write -- "all=$?" }
## STDOUT:
next=7
all=0
## END
## stderr-json: ""
## status: 0
