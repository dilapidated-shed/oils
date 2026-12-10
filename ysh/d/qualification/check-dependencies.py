#!/usr/bin/env python3
"""Compare dependency reports without executing the inspected shell source."""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile


def observe(binary, source, *flags):
    return subprocess.run(
        [binary, "--tool", "deps", *flags],
        input=source, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        timeout=10, check=False,
    )


def validate_reference_fixtures(reference, native):
    fixture = Path("test/tools-deps.sh").read_bytes()
    case_body = fixture.split(b"\ntest-deps() {\n", 1)[1].split(b"\nDISABLED-test-deps-2", 1)[0]
    pairs = re.findall(rb"^  assert-deps <<EOF 3<<DEPS\n(.*?)^EOF\n(.*?)^DEPS",
                       case_body, flags=re.MULTILINE | re.DOTALL)
    assert pairs
    for source, expected in pairs:
        for shell in (reference, native):
            result = observe(shell, source)
            assert result.returncode == 0, (shell, result)
            assert result.stdout == expected, (shell, result, expected)

    # Same retained script used by tools/smoke-test.sh:test-deps.
    smoke_script = "regtest/aports-html.sh"
    old, new = (observe(shell, b"", smoke_script) for shell in (reference, native))
    assert old.returncode == new.returncode == 0, (old, new)
    assert old.stdout and sorted(old.stdout.splitlines()) == sorted(new.stdout.splitlines()), (old, new)


def validate_command_reports(reference, native):
    cases = [
        (b'FOO=$(make-env) "git" status; git branch; sudo echo hi',
         {b"make-env", b"git", b"sudo", b"echo"}),
        (b'echo $(nested) > "$(capture)"; printf "%s" <(process-input)',
         {b"nested", b"capture", b"process-input"}),
        (b'var result = $(maker)\nproc userProc { curl input }; userProc\n',
         {b"maker", b"curl", b"userProc"}),
        (b'$(resolve-program) argument', {b"resolve-program"}),
        (b'"$CMD" input; ~/bin/runner; {bin,other}/runner', set()),
        (b'cat input; rm output; sleep 5; echo done; builtin cat', {b"cat", b"rm", b"sleep"}),
    ]
    # Python's dictionary order and D's first-seen order can differ.
    for source, expected in cases:
        for shell in (reference, native):
            result = observe(shell, source)
            assert result.returncode == 0, (shell, result)
            entries = result.stdout.splitlines()
            assert len(entries) == len(expected) and set(entries) == expected, (shell, result, expected)

    with tempfile.TemporaryDirectory() as work:
        script = Path(work, "input.grease")
        touched = Path(work, "unwanted")
        script.write_text(f"touch {touched}\necho \"$(other)\"\n")
        for shell in (reference, native):
            result = observe(shell, b"", script)
            assert result.returncode == 0 and set(result.stdout.splitlines()) == {b"touch", b"other"}, result
            assert not touched.exists(), shell
            result = observe(shell, b"", "-c", 'source does-not-exist\nexternal')
            assert result.returncode == 0 and result.stdout == b"external\n", result
            result = observe(shell, b"external\nvar =\n")
            assert result.returncode == 2 and not result.stdout, result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        osh = Path(work, "osh-d")
        osh.symlink_to(args.native.resolve())
        validate_reference_fixtures(Path("bin/osh").resolve(), osh)
    validate_command_reports(Path("bin/ysh").resolve(), args.native.resolve())
    print("dependency tool: unchanged OSH examples and native YSH static reports passed")


if __name__ == "__main__":
    main()
