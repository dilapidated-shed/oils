## our_shell: ysh

#### foreground waits retain their own statuses and account for background child exits
python3 -c r'''
from pathlib import Path
import os
import signal
import subprocess
import sys
import time


# This Linux worker controls the background exit while the shell is waiting
# on a foreground operation. Open the pidfds before releasing the FIFO, so
# the observation does not depend on a sleep or a recyclable numeric PID.
worker = r"""
from pathlib import Path
import os
import select
import sys

leader = int(Path("leader").read_text())
tail = int(sys.argv[1])
if len(sys.argv) == 3:
    assert sys.stdin.buffer.read() == b"payload\n", "foreground pipeline lost its input"
descriptors = [os.pidfd_open(pid) for pid in (leader, tail)]
try:
    with open("release", "w") as fifo:
        fifo.write("released")
    for descriptor in descriptors:
        poll = select.poll()
        poll.register(descriptor, select.POLLIN)
        assert poll.poll(1000), "background stage did not exit"
finally:
    for descriptor in descriptors:
        os.close(descriptor)
"""

prefix = """
shopt --unset no_parse_osh
shopt --set pipefail
{ cat < release >/dev/null; exit 17 } | { cat >/dev/null; exit 11 } &
var tail = $!
jobs -p > leader
"""
suffix = """
if wait --all { write -- all=0 } else { write -- "all=$?" }
if wait $tail { write -- saved=0 } else { write -- "saved=$?" }
"""
cases = (
    ("external", """
if python3 worker.py $tail { write -- foreground=0 } else { write -- "foreground=$?" }
""", b"foreground=0\n"),
    ("forkwait", """
shopt --unset errexit
forkwait { python3 worker.py $tail; exit 23 }
write -- "foreground=$?"
shopt --set errexit
""", b"foreground=23\n"),
    ("pipeline", """
shopt --unset errexit
{ write -- payload; exit 29 } | python3 worker.py $tail pipe
write -- "foreground=$?"
shopt --set errexit
""", b"foreground=29\n"),
    ("capture", """
var bytes = $(python3 worker.py $tail; write -- captured)
write -- "foreground=$bytes"
""", b"foreground=captured\n"),
)

failures = []
deadline = time.monotonic() + 2.5
for name, command, expected in cases:
    directory = Path(name)
    directory.mkdir()
    os.mkfifo(directory / "release")
    (directory / "worker.py").write_text(worker)
    shell = subprocess.Popen([sys.argv[1], "-c", prefix + command + suffix],
                             cwd=directory, start_new_session=True,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        stdout, stderr = shell.communicate(timeout=deadline - time.monotonic())
    except subprocess.TimeoutExpired:
        try:
            os.killpg(shell.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        stdout, stderr = shell.communicate()
        failures.append((name, "foreground wait timed out", stdout, stderr))
        break
    actual = (stdout, stderr, shell.returncode)
    if actual == (expected + b"all=0\nsaved=11\n", b"", 0):
        print(name)
    else:
        failures.append((name, actual))
assert not failures, failures
''' $[ENV.SH]
## STDOUT:
external
forkwait
pipeline
capture
## END
## stderr-json: ""
## status: 0
