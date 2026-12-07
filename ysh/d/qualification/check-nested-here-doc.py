#!/usr/bin/env python3
"""Qualify native parsing of nested command substitutions with here-documents."""

import argparse
from pathlib import Path
import subprocess
from time import monotonic


EXPECTED_OUTPUT = "body 2 ) $( \" '\nbody 1 ) $( \" '\nbody 0 ) $( \" '\nleaf\nresumed\n"


def nested_capture(depth, quoted, leaf="write -- leaf\n"):
    quote = '"' if quoted else ""
    source = leaf
    for level in range(depth):
        delimiter = f"END_{level}"
        body = f"body {level} ) $( \" '\n"
        source = (f"cat <<'{delimiter}'; write -- {quote}$(\n{source}){quote}\n"
                  f"{body}{delimiter}\n")
    return source


def check(binary, name, source, timeout, *, status=0, stdout="", syntax_only=True):
    argv = [str(binary), "--norc"]
    if syntax_only:
        argv.append("-n")
    start = monotonic()
    try:
        result = subprocess.run(argv, input=source, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise SystemExit(f"{name} exceeded {timeout:g} seconds") from None
    if (result.returncode, result.stdout) != (status, stdout) or bool(result.stderr) != bool(status):
        raise SystemExit(f"{name} returned {result.returncode} with stdout={result.stdout!r} "
                         f"and stderr={result.stderr!r}")
    print(f"{name} passed in {monotonic() - start:.3f} seconds", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--timeout", type=float, default=5)
    args = parser.parse_args()
    binary = args.binary.resolve()

    for quoted in (False, True):
        label = "quoted" if quoted else "unquoted"
        source = nested_capture(3, quoted)
        check(binary, f"{label} output", source + "write -- resumed\n", args.timeout,
              stdout=EXPECTED_OUTPUT, syntax_only=False)

        source = nested_capture(3, quoted, leaf="write -- >\n")
        check(binary, f"{label} invalid inner redirect", source, args.timeout, status=2)

        # The old scanner recursively reread the same inner spans, which
        # exceeded this budget by a wide margin at this nesting depth.
        source = nested_capture(14, quoted)
        check(binary, f"{label} depth 14", source, args.timeout)
        opener = 'write -- "$(\n' if quoted else "write -- $(\n"
        check(binary, f"{label} depth 14 with missing close", opener + source, args.timeout, status=2)


if __name__ == "__main__":
    main()
