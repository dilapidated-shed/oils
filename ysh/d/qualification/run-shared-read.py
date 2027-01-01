#!/usr/bin/env python3
"""Check the original shared OSH read fixture in a fresh host-run scope."""
import argparse
from collections import Counter
import csv
from importlib import import_module
from pathlib import Path
import subprocess
import sys


# Reuse the existing host driver while keeping both command-line entrypoints.
gate = import_module("run-inherited-spec")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, help="fresh evidence directory")
    parser.add_argument("--python2", default="python2.7")
    args = parser.parse_args()

    session = gate.Run("shared-read", output_dir=args.output_dir,
                       python2=args.python2)
    session.record_input(Path(__file__).resolve())
    session.record_checkpoint()
    _, checkpoint = gate.load_checkpoint()
    fixture = gate.SHARED_FIXTURE
    expected = checkpoint[fixture]
    found, status = gate.run_fixture(session, fixture, "osh", set(expected),
                                     stem="shared-builtin-read")
    for shell in ("native-osh", "osh"):
        counts = Counter(verdict for (_, label), verdict in found.items()
                         if label == shell)
        details = " ".join(f"{verdict}={count}"
                           for verdict, count in sorted(counts.items()))
        print(f"shared builtin-read: {shell} {details} harness exit={status}")

    regressions = gate.check_regressions(fixture, expected, found)
    for entry in regressions:
        print("CURRENT CHECKPOINT REGRESSION {}:{} {} {} -> {}".format(*entry))
    # The checkpoint predates positive timeouts and escaped trailing IFS
    # whitespace. Neither historical failures nor reference alternatives
    # should excuse losing a strict pass in the D interpreter.
    missing = [case for (case, label), verdict in found.items()
               if label == "native-osh" and verdict != "pass"]
    if missing:
        print("D read requires a strict pass for every case. Recheck", sorted(missing))
    if regressions or missing:
        return 1
    session.complete()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, RuntimeError, csv.Error, subprocess.CalledProcessError) as error:
        print(f"shared-read: {error}", file=sys.stderr)
        sys.exit(2)
