#!/usr/bin/env python3
"""Exercise pipeline suspension in D. The reference marks issue 1087 N-I."""

import os
from pathlib import Path
import pty
import re
import select
import signal
import sys
import tempfile
import time


def worker(stage):
    def identify(event):
        os.write(2, f"{event} {stage} {os.getpid()} {os.getpgrp()}\n".encode())

    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGCONT, lambda *_: identify("resumed"))
    identify("ready")
    data = sys.stdin.buffer.readline()
    os.write(1, stage.encode() + b":" + data)


def check(binary, directory):
    shell_pid, master = pty.fork()
    if not shell_pid:
        try:
            os.chdir(directory)
            env = dict(os.environ, HOME=directory, TERM="dumb", INPUTRC="/dev/null",
                       PS1="stop> ", YSH_HISTFILE="")
            os.execve(binary, [binary, "--norc", "-i"], env)
        finally:
            os._exit(127)

    group = None
    pending = b""

    def expect(pattern):
        nonlocal pending
        deadline = time.monotonic() + 3
        while True:
            match = re.search(pattern, pending)
            if match:
                pending = pending[match.end():]
                return match.groups()
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                raise AssertionError((pattern, pending))
            data = os.read(master, 4096)
            if not data:
                raise AssertionError(("shell exited", pending))
            pending += data

    def prompt():
        expect(rb"ysh stop> ")
        assert os.tcgetpgrp(master) == shell_pid

    def identities(event):
        nonlocal group
        result = {}
        for _ in range(3):
            stage, pid, pgid = expect(event + rb" (first|middle|last) (\d+) (\d+)\r\n")
            assert int(pgid) > 1 and int(pgid) != shell_pid
            if group is None:
                group = int(pgid)
            assert group == int(pgid) == os.tcgetpgrp(master)
            result[stage] = int(pid)
        assert len(set(result.values())) == 3 and result[b"first"] == group
        return result

    try:
        prompt()
        for finish in (b"data\r", b"\x03"):
            command = b" | ".join(b"python3 worker.py " + stage
                                  for stage in (b"first", b"middle", b"last"))
            os.write(master, command + b"\r")
            original = identities(b"ready")
            job = None
            for attempt in range(2):
                os.write(master, b"\x1a")
                (number,) = expect(rb"\[%%(\d+)\] PID \d+ Stopped with signal %d" % signal.SIGTSTP)
                if job is None:
                    job = number
                assert job == number
                prompt()
                os.write(master, b'write -- "status=$? parts=${PIPESTATUS[*]}"\r')
                stopped = str(128 + signal.SIGTSTP).encode()
                expect(b"status=" + stopped + b" parts=" + b" ".join([stopped] * 3) + rb"\r\n")
                prompt()
                os.write(master, b"jobs -p\r")
                expect(rb"jobs -p\r\n%d\r\n" % group)
                prompt()
                os.write(master, b"fg %-" + b"\r" if attempt else b"fg %" + job + b"\r")
                resumed = identities(b"resumed")
                assert resumed == original
            os.write(master, finish)
            if finish == b"data\r":
                expect(rb"last:middle:first:data\r\n")
            prompt()
            group = None
            os.write(master, b'write -- "status=$?"\r')
            expect(rb"status=0\r\n" if finish == b"data\r" else rb"status=130\r\n")
            prompt()
            os.write(master, b"fg\r")
            expect(rb"No job to put in the foreground")
            prompt()

        # The final process exits before consuming the full stream. The
        # shell must release the read end before it waits for the writer.
        os.write(master, b"yes | head -n 1\r")
        expect(rb"\r\ny\r\n")
        prompt()
    finally:
        for pgid in {group, os.tcgetpgrp(master), shell_pid}:
            if pgid and pgid > 1:
                try:
                    os.killpg(pgid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        os.waitpid(shell_pid, 0)
        os.close(master)


if __name__ == "__main__":
    if Path(__file__).name == "worker.py":
        worker(sys.argv[1])
    else:
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "worker.py").symlink_to(Path(__file__).resolve())
            check(str(Path(sys.argv[1]).resolve()), directory)
        print("Repeated pipeline suspend, resume, input, interrupt and early reader exit passed")
