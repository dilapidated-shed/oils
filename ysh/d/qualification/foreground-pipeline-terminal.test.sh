## our_shell: ysh

#### a foreground pipeline owns terminal input, receives Ctrl-C, and supports a last-stage builtin
python3 -c r'''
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
PROMPT = rb"ysh pipe-tty> "
PHASE_TIMEOUT = 1.5
shell = Path(sys.argv[1]).resolve()
env = dict(os.environ, HOME=str(Path.cwd()), TERM="dumb", INPUTRC="/dev/null",
           PS1="pipe-tty> ", YSH_HISTFILE=str(Path("history").resolve()))
Path("pipeline-worker.py").write_text(r"""
import os
import signal
import sys
import time

def wait_for_terminal(fd):
    # The reference can start a process before giving it the terminal.
    deadline = time.monotonic() + 1.5
    while os.tcgetpgrp(fd) != os.getpgrp():
        assert time.monotonic() < deadline, "pipeline did not receive the terminal"
        time.sleep(0.005)

stage = sys.argv[1]
signal.signal(signal.SIGINT, signal.SIG_DFL)
group = os.getpgrp()
os.write(2, f"stage {stage} {os.getpid()} {group}\n".encode())
if stage == "tty-job":
    with open("/dev/tty", "rb", buffering=0) as terminal:
        wait_for_terminal(terminal.fileno())
        data = terminal.readline()
else:
    if stage == "first":
        wait_for_terminal(0)
    data = sys.stdin.buffer.readline()
assert data.endswith(b"\n"), data
os.write(1, stage.encode() + b":" + data)
""")

shell_pid, master = pty.fork()
if not shell_pid:
    try:
        os.execve(shell, [str(shell), "--norc", "-i"], env)
    finally:
        os._exit(127)

pending = b""
cleanup = {shell_pid}
reaped = False


def expect(pattern):
    global pending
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


def send(line):
    os.write(master, line + ENTER)


def expect_prompt():
    expect(PROMPT)
    assert os.tcgetpgrp(master) == shell_pid


def expect_terminal_group(group):
    deadline = time.monotonic() + PHASE_TIMEOUT
    while os.tcgetpgrp(master) != group:
        assert time.monotonic() < deadline, (group, os.tcgetpgrp(master))
        time.sleep(0.005)


def expect_pipeline(*stages):
    identity = {}
    for _ in stages:
        stage, pid, group = expect(rb"stage (\w+) (\d+) (\d+)\r\n").groups()
        identity[stage] = (int(pid), int(group))
        cleanup.add(int(group))
    assert set(identity) == set(stages), identity
    leader, group = identity[b"first"]
    assert leader == group != shell_pid, (identity, shell_pid)
    assert all(stage_group == group for _, stage_group in identity.values()), identity
    expect_terminal_group(group)
    return group


pipeline = (b"python3 pipeline-worker.py first | python3 pipeline-worker.py middle"
            b" | python3 pipeline-worker.py last")
try:
    expect_prompt()

    send(pipeline)
    group = expect_pipeline(b"first", b"middle", b"last")
    send(b"pipeline-input")
    expect(rb"\r\nlast:middle:first:pipeline-input\r\n")
    expect_prompt()
    cleanup.remove(group)
    print("foreground group and terminal input")

    send(pipeline)
    group = expect_pipeline(b"first", b"middle", b"last")
    os.write(master, b"\x03")
    expect_prompt()
    cleanup.remove(group)
    send(b'write -- "status=$? parts=${PIPESTATUS[*]}"')
    expect(rb"\r\nstatus=130 parts=130 130 130\r\n" + PROMPT)
    print("interrupt and terminal return")

    send(b"python3 pipeline-worker.py first | read -r pipeline_value")
    group = expect_pipeline(b"first")
    send(b"builtin-input")
    expect_prompt()
    cleanup.remove(group)
    send(b'write -- "$pipeline_value"')
    expect(rb"\r\nfirst:builtin-input\r\n" + PROMPT)
    print("last-stage builtin retains its value")

    send(b"write -- data | forkwait { python3 pipeline-worker.py tty-job }")
    group = int(expect(rb"stage tty-job \d+ (\d+)\r\n").group(1))
    cleanup.add(group)
    assert group != shell_pid, group
    expect_terminal_group(group)
    send(b"forkwait-input")
    expect(rb"\r\ntty-job:forkwait-input\r\n")
    expect_prompt()
    cleanup.remove(group)
    print("last-stage forkwait reads the terminal")

    os.write(master, b"\x04")
    deadline = time.monotonic() + PHASE_TIMEOUT
    while True:
        child, status = os.waitpid(shell_pid, os.WNOHANG)
        if child:
            reaped = True
            assert status == 0, status
            break
        assert time.monotonic() < deadline, "shell did not exit on terminal EOF"
        time.sleep(0.005)
finally:
    if not reaped:
        for group in cleanup:
            try:
                os.killpg(group, signal.SIGKILL)
            except ProcessLookupError:
                pass
        os.waitpid(shell_pid, 0)
    os.close(master)
''' $[ENV.SH]
## STDOUT:
foreground group and terminal input
interrupt and terminal return
last-stage builtin retains its value
last-stage forkwait reads the terminal
## END
## stderr-json: ""
## status: 0
