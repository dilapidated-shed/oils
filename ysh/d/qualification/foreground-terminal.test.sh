## our_shell: ysh

#### an external foreground job owns the terminal, stops, and resumes in the same process
python3 -c r'''
from contextlib import contextmanager
import errno
import os
from pathlib import Path
import pty
import re
import select
import signal
import sys
import time


ENTER = b"\r"
PROMPT = rb"ysh tty-test> "
PHASE_TIMEOUT = 1.5
shell = Path(sys.argv[1]).resolve()
env = dict(os.environ, HOME=str(Path.cwd()), TERM="dumb", INPUTRC="/dev/null",
           PS1="tty-test> ", YSH_HISTFILE=str(Path("history").resolve()))
Path("foreground-worker.py").write_text(r"""
import os
from pathlib import Path
import signal
import sys
import time

def identity(label):
    message = f"{label} {os.getpid()} {os.getpgrp()} {os.tcgetpgrp(0)}\n"
    os.write(1, message.encode())

def continued(signum, frame):
    identity("resumed")

if len(sys.argv) > 1:
    label = sys.argv[1]
    if label == "background":
        recorded = Path("background.tmp")
        recorded.write_text(f"{os.getpid()} {os.getpgrp()} {os.tcgetpgrp(0)}\n")
        recorded.rename("background.identity")
    elif label == "notice":
        deadline = time.monotonic() + 2
        while not Path("release-notice").exists():
            assert time.monotonic() < deadline, "notification worker was never released"
            time.sleep(0.005)
        sys.exit(7)
    else:
        identity(label)
    sys.exit(0)

signal.signal(signal.SIGCONT, continued)
identity("owner")
assert sys.stdin.buffer.readline() == b"first-read\n"
os.write(1, b"read-complete\n")
while True:
    signal.pause()
""")


def launch_shell():
    os.execve(shell, [str(shell), "--norc", "-i"], env)


@contextmanager
def terminal(nested=False):
    child, master = pty.fork()
    if not child:
        try:
            if not nested:
                launch_shell()
            original = os.getpgrp()
            start, release = os.pipe()
            nested_child = os.fork()
            if not nested_child:
                os.close(release)
                assert os.read(start, 1) == b"+"
                os.close(start)
                launch_shell()
            os.close(start)
            print("nested", nested_child, original, flush=True)
            os.write(release, b"+")
            os.close(release)
            _, raw = os.waitpid(nested_child, 0)
            print("restored", os.tcgetpgrp(0), os.waitstatus_to_exitcode(raw), flush=True)
            os._exit(0)
        finally:
            os._exit(127)

    pending = b""
    group_to_kill = [child]
    reaped = False

    def expect(pattern):
        nonlocal pending
        deadline = time.monotonic() + PHASE_TIMEOUT
        while True:
            match = re.search(pattern, pending)
            if match:
                pending = pending[match.end():]
                return match
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([master], [], [], remaining)[0], (pattern, pending)
            try:
                data = os.read(master, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                data = b""
            assert data, (pattern, pending)
            pending += data

    def send(value):
        os.write(master, value)

    def finish():
        nonlocal reaped
        deadline = time.monotonic() + PHASE_TIMEOUT
        while time.monotonic() < deadline:
            result, status = os.waitpid(child, os.WNOHANG)
            if result:
                reaped = True
                assert status == 0, status
                return
            time.sleep(0.005)
        raise AssertionError("shell did not exit on terminal EOF")

    try:
        yield child, master, expect, send, finish, group_to_kill
    finally:
        if not reaped:
            for group in reversed(group_to_kill):
                try:
                    os.killpg(group, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            os.waitpid(child, 0)
        os.close(master)


with terminal() as (shell_pid, master, expect, send, finish, cleanup):
    expect(PROMPT)
    assert os.tcgetpgrp(master) == shell_pid
    send(b"python3 foreground-worker.py" + ENTER)
    worker_pid, group, foreground = map(int, expect(rb"owner (\d+) (\d+) (\d+)\r\n").groups())
    if group != shell_pid:
        cleanup.append(group)
    assert worker_pid == group == foreground != shell_pid, (shell_pid, worker_pid, group, foreground)

    send(b"first-read" + ENTER)
    expect(rb"read-complete\r\n")
    send(b"\x1a")
    expect(PROMPT)
    assert os.tcgetpgrp(master) == shell_pid
    send(b'write -- "$?"' + ENTER)
    expect(rb"\r\n148\r\n" + PROMPT)
    send(b"jobs -p" + ENTER)
    expect(rb"\r\n" + str(worker_pid).encode() + rb"\r\n" + PROMPT)

    send(b"fg %1" + ENTER)
    resumed = tuple(map(int, expect(rb"resumed (\d+) (\d+) (\d+)\r\n").groups()))
    assert resumed == (worker_pid, worker_pid, worker_pid), resumed
    send(b"\x03")
    assert expect(rb"\[%1\].* Done\r\n|" + PROMPT).group(0) == PROMPT
    assert os.tcgetpgrp(master) == shell_pid
    send(b'write -- "$?"' + ENTER)
    expect(rb"\r\n130\r\n" + PROMPT)
    send(b"jobs -p" + ENTER)
    expect(rb"jobs -p\r\n" + PROMPT)
    send(b"\x04")
    finish()
print("stop, resume, interrupt")

with terminal() as (shell_pid, master, expect, send, finish, cleanup):
    expect(PROMPT)
    send(b"forkwait { python3 foreground-worker.py forkwait-owner }" + ENTER)
    worker_pid, group, foreground = map(int, expect(rb"forkwait-owner (\d+) (\d+) (\d+)\r\n").groups())
    assert worker_pid == group == foreground != shell_pid, (shell_pid, worker_pid, group, foreground)
    expect(PROMPT)
    assert os.tcgetpgrp(master) == shell_pid

    send(b"fork { python3 foreground-worker.py background }" + ENTER)
    expect(PROMPT)
    identity = Path("background.identity")
    deadline = time.monotonic() + PHASE_TIMEOUT
    while not identity.exists():
        assert time.monotonic() < deadline, "background job did not start"
        time.sleep(0.005)
    worker_pid, group, foreground = map(int, identity.read_text().split())
    assert worker_pid == group != foreground == shell_pid, (shell_pid, worker_pid, group, foreground)
    assert os.tcgetpgrp(master) == shell_pid
    send(b"wait $!; write -- waited" + ENTER)
    expect(rb"\r\nwaited\r\n" + PROMPT)
    send(b"\x04")
    finish()
print("foreground and background fork groups")

def expect_done(expect, send, job_id, kind, pid):
    notice = rb"\[%%%d\] %s %d Done\r\n" % (job_id, kind, pid)
    event = notice + b"|" + PROMPT
    Path("release-notice").touch()
    deadline = time.monotonic() + PHASE_TIMEOUT
    while True:
        assert time.monotonic() < deadline, "blank lines did not report job completion"
        send(ENTER)
        if expect(event).group(0).startswith(b"[%"):
            expect(PROMPT)
            break
        time.sleep(0.005)
    send(ENTER)
    assert expect(event).group(0) == PROMPT, "job completion was reported again"
    Path("release-notice").unlink()


with terminal() as (_, _, expect, send, finish, cleanup):
    expect(PROMPT)
    send(b"shopt -u errexit" + ENTER)
    expect(PROMPT)
    send(b"fork { python3 foreground-worker.py notice }" + ENTER)
    pid = int(expect(rb"\[%1\] PID (\d+) Started\r\n").group(1))
    cleanup.append(pid)
    expect(PROMPT)
    send(b"false" + ENTER)
    expect(PROMPT)
    expect_done(expect, send, 1, b"PID", pid)
    send(b'write -- "last=$?"; jobs; wait $!; write -- "waited=$?"' + ENTER)
    expect(rb"\r\nlast=1\r\n%%1 %d  Exited [^\r\n]+\r\nwaited=7\r\n" % pid + PROMPT)

    send(b"shopt -u no_parse_osh" + ENTER)
    expect(PROMPT)
    send(b"python3 foreground-worker.py notice | true &" + ENTER)
    job_id, last = map(int, expect(rb"\[%(\d+)\] PID (\d+) Started\r\n").groups())
    expect(PROMPT)
    send(b"jobs -p" + ENTER)
    group = int(expect(rb"\r\n(\d+)\r\n" + PROMPT).group(1))
    cleanup.append(group)
    assert group != last, (group, last)
    expect_done(expect, send, job_id, b"PGID", group)
    send(b'wait $!; write -- "waited=$?"' + ENTER)
    expect(rb"\r\nwaited=0\r\n" + PROMPT)
    send(b"\x04")
    finish()
print("background completion and wait status")

with terminal(nested=True) as (_, master, expect, send, finish, cleanup):
    shell_pid, original = map(int, expect(rb"nested (\d+) (\d+)\r\n").groups())
    cleanup.append(shell_pid)
    expect(PROMPT)
    assert os.tcgetpgrp(master) == shell_pid != original
    send(b"\x04")
    restored, status = map(int, expect(rb"restored (\d+) (\d+)\r\n").groups())
    assert restored == original and status == 0, (restored, original, status)
    finish()
print("restore original terminal group")
''' $[ENV.SH]
## STDOUT:
stop, resume, interrupt
foreground and background fork groups
background completion and wait status
restore original terminal group
## END
## stderr-json: ""
## status: 0
