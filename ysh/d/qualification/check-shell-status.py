#!/usr/bin/env python3
"""Compare interactive status reporting and the login flag with Grease."""

from pathlib import Path
import os
import re
import subprocess
import sys


def observe(shell, flags, source):
    shell_env = dict(os.environ, YSH_HISTFILE="", PS1="status> ")
    result = subprocess.run(
        [shell, "--norc", "--print-status", *flags],
        input=source, capture_output=True, env=shell_env, timeout=5, check=False,
    )
    diagnostic = re.sub(rb"errexit PID [0-9]+:", b"errexit PID:", result.stderr)
    return result.returncode, result.stdout, diagnostic


def main():
    native = Path(sys.argv[1]).resolve()
    reference = Path("bin/ysh").resolve()
    cases = [
        (["-i", "+o", "errexit"], b'echo hello\n\nfalse\n# skipped\necho "$?"\n', 0,
         b"hello\nSTATUS\t0\nSTATUS\t0\nSTATUS\t1\nSTATUS\t1\n1\nSTATUS\t0\n^D\nSTATUS\t0\n"),
        (["-i"], b"if (true) {\necho multi\n}\n", 0, b"multi\nSTATUS\t0\n^D\nSTATUS\t0\n"),
        (["-i"], b"echo hi\nreturn 7\n", 7, b"hi\nSTATUS\t0\nSTATUS\t7\n"),
        (["-i"], b"echo hi\nexit 7\n", 7, b"hi\nSTATUS\t0\n"),
        (["-ic", "echo hello;false"], b"", 1, b"hello\nSTATUS\t1\nSTATUS\t1\n"),
        (["-ic", ""], b"", 0, b"STATUS\t0\n"),
        (["-ic", "exit 7"], b"", 7, b""),
        (["-c", "echo direct"], b"", 0, b"direct\n"),
        ([], b"echo batch\n", 0, b"batch\n"),
        (["--login", "-c", "echo long-login"], b"", 0, b"long-login\n"),
        (["+l", "-c", "echo short-login"], b"", 0, b"short-login\n"),
        (["-ilc", "echo login"], b"", 0, b"login\nSTATUS\t0\nSTATUS\t0\n"),
    ]
    for flags, data, status, stdout in cases:
        expected = observe(reference, flags, data)
        assert expected[:2] == (status, stdout), (flags, data, expected)
        actual = observe(native, flags, data)
        assert actual == expected, (flags, data, actual, expected)
    print(f"shell status: {len(cases)} paired CLI cases passed")


if __name__ == "__main__":
    main()
