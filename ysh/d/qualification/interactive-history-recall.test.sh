## our_shell: ysh

#### a terminal edits and completes shell input, recalls history, and cancels incomplete input
python3 -c r'''
from contextlib import contextmanager
import errno
import os
from pathlib import Path
import pty
import select
import signal
import sys
import time

UP = b"\x1b[A"
DOWN = b"\x1b[B"
END = b"\x05"
BACK = b"\x02"
TAB = b"\t"
ENTER = b"\r"
NEWLINE = b"\r\n"
PHASE_TIMEOUT = 2

@contextmanager
def terminal(shell, arguments, history):
    env = dict(os.environ, HOME=str(Path.cwd()), TERM="dumb", INPUTRC="/dev/null",
               PS1="recall> ", YSH_HISTFILE=str(history), HISTFILE=str(history))
    child, master = pty.fork()
    if not child:
        try:
            os.execve(shell, [str(shell)] + arguments, env)
        finally:
            os._exit(127)

    pending = b""
    status = None
    def expect(marker):
        nonlocal pending
        deadline = time.monotonic() + PHASE_TIMEOUT
        while marker not in pending:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([master], [], [], remaining)[0], (marker, pending)
            try:
                incoming = os.read(master, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                incoming = b""
            assert incoming, (marker, pending)
            pending += incoming
        end = pending.index(marker) + len(marker)
        received, pending = pending[:end], pending[end:]
        return received

    def send(value):
        os.write(master, value)

    def cancel(prompt):
        send(b"\x03")
        # The Python reference can receive SIGINT before it waits in select.
        # The native editor must recover from the first signal.
        if shell.name != "ysh-d" and not pending and not select.select([master], [], [], 0.1)[0]:
            send(b"\x03")
        return expect(NEWLINE + prompt)

    def finish(visible_eof=True):
        nonlocal status
        send(b"\x04")
        if visible_eof:
            expect(b"^D" + NEWLINE)
        deadline = time.monotonic() + PHASE_TIMEOUT
        while time.monotonic() < deadline:
            pid, result = os.waitpid(child, os.WNOHANG)
            if pid:
                status = result
                assert status == 0, status
                return
            time.sleep(0.01)
        raise AssertionError("shell did not exit after terminal EOF")

    try:
        yield expect, send, finish, cancel
    finally:
        if status is None:
            try:
                os.kill(child, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(child, 0)
        os.close(master)

ysh = Path(sys.argv[1]).resolve()
history = Path("ysh.history")
history.write_text("write -- loaded\n")
prompt = b"ysh recall> "
with terminal(ysh, [], history) as (expect, send, finish, cancel):
    expect(prompt)

    send(UP + END + b"-edited" + ENTER)
    expect(NEWLINE + b"loaded-edited" + NEWLINE + prompt)
    send(b"write -- recent" + ENTER)
    expect(NEWLINE + b"recent" + NEWLINE + prompt)
    send(UP + UP + ENTER)
    expect(NEWLINE + b"loaded-edited" + NEWLINE + prompt)

    send(b"write -- draft" + UP + UP + DOWN + DOWN + ENTER)
    expect(NEWLINE + b"draft" + NEWLINE + prompt)
    send(b"history -c" + ENTER)
    expect(NEWLINE + prompt)
    send(b"write -- after-clear" + UP + ENTER)
    expect(NEWLINE + b"after-clear" + NEWLINE + prompt)

    send(b"false" + ENTER)
    expect(NEWLINE + prompt)
    send(b"if (true) {" + ENTER)
    expect(NEWLINE + b"> ")
    send(b"write -- skipped" + ENTER)
    expect(NEWLINE + b"> ")
    send(b"unsubmitted")
    expect(b"unsubmitted")
    cancelled = cancel(prompt)
    send(b"write -- status:$?" + ENTER)
    resumed = expect(NEWLINE + b"status:1" + NEWLINE + prompt)
    assert NEWLINE + b"skipped" + NEWLINE not in cancelled + resumed, (cancelled, resumed)
    finish()
assert history.read_text().splitlines() == [
    "write -- after-clear", "false", "if (true) {", "write -- skipped", "write -- status:$?",
]

if ysh.name == "ysh-d":
    osh = Path("osh-d").absolute()
    osh.symlink_to(ysh)
else:
    osh = ysh.with_name("osh")
history = Path("osh.history")
history.write_text("echo from-osh\n")
with terminal(osh, ["--norc", "-i"], history) as (expect, send, finish, _):
    expect(b"recall> ")
    send(UP + ENTER)
    expect(NEWLINE + b"from-osh" + NEWLINE + b"recall> ")
    finish()
assert history.read_text().splitlines() == ["echo from-osh", "echo from-osh"]

Path("fixture file").touch()
Path("dir-choice").mkdir()
with terminal(ysh, ["--norc", "-i"], Path("tab.history")) as (expect, send, finish, _):
    expect(prompt)
    # Limit default command completion to builtins and the fixture directory.
    # A host executable such as writelog also matches the prefix "writ".
    send(b"setglobal ENV.PATH = \"\"" + ENTER)
    expect(NEWLINE + prompt)
    send(b"writ" + TAB + b"-- command" + ENTER)
    expect(NEWLINE + b"command" + NEWLINE + prompt)
    send(b"write -- fix" + TAB + ENTER)
    expect(NEWLINE + b"fixture file" + NEWLINE + prompt)
    send(b"write -- dir-ch" + TAB + ENTER)
    expect(NEWLINE + b"dir-choice/" + NEWLINE + prompt)
    send(b"write --sep : -- fix --tail" + BACK * 7 + TAB + ENTER)
    expect(NEWLINE + b"fixture file:--tail" + NEWLINE + prompt)
    send(b"var COMPLETE_SHELL_TAG = 'var-result'" + ENTER)
    expect(NEWLINE + prompt)
    send(b"write -- $COMPLETE_SHELL_T" + TAB + ENTER)
    expect(NEWLINE + b"var-result" + NEWLINE + prompt)
    send(b"complete -W 'plugin-one plugin-two' write" + ENTER)
    expect(NEWLINE + prompt)
    send(b"write -- plugin-o" + TAB + ENTER)
    expect(NEWLINE + b"plugin-one" + NEWLINE + prompt)
    finish()

with terminal(osh, ["--norc", "-i"], Path("osh-tab.history")) as (expect, send, finish, cancel):
    osh_prompt = b"recall> "
    expect(osh_prompt)
    send(b"completion_hook() { COMPREPLY=(hooked); }; complete -F completion_hook echo" + ENTER)
    expect(NEWLINE + osh_prompt)
    send(b"echo hoo" + TAB + ENTER)
    expect(NEWLINE + b"hooked" + NEWLINE + osh_prompt)
    send(b"echo $(touch tab-witness) hoo" + TAB)
    expect(b"hooked ")
    assert not Path("tab-witness").exists()
    cancel(osh_prompt)
    finish()

with terminal(ysh, ["--norc", "-i"], Path("redirect.history")) as (expect, send, finish, _):
    expect(prompt)
    send(b"exec > redirected" + ENTER)
    expect(NEWLINE + prompt)

    # Redirected stdout forces plain terminal input on both implementations.
    send(b"if (true) {" + ENTER)
    expect(NEWLINE + b"> ")
    send(b"write -- skipped" + ENTER)
    expect(NEWLINE + b"> ")
    send(b"unsubmitted")
    expect(b"unsubmitted")
    send(b"\x03")
    expect(b"^C")
    send(ENTER)
    expect(NEWLINE + b"> ")
    send(b"}" + ENTER)
    expect(NEWLINE + prompt)
    send(b"write -- status:$?" + ENTER)
    expect(NEWLINE + prompt)

    send(b"write -- after-redirect" + ENTER)
    expect(NEWLINE + prompt)
    finish(visible_eof=False)
assert Path("redirected").read_bytes() == b"status:130\nafter-redirect\n^D\n"
''' $[ENV.SH]
## stdout-json: ""
