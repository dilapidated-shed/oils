#!/usr/bin/env python3
"""Compare the original shared OSH read fixture against native D and Oils.

Python drives the unchanged spec harness only; ysh-d executes source in D.
Expected failures remain visible rather than being waived.
"""
import csv
import hashlib
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
RESULTS = ROOT / "ysh/d/.build/inherited-spec"
FIXTURE = "spec/builtin-read.test.sh"
MATCH_RESULTS = frozenset(("pass", "ok", "ok-2", "ok-3", "ok-4", "BUG", "BUG-2", "N-I"))
TIMEOUT_RESULTS = frozenset(("TIME",))
RESULT_LABELS = MATCH_RESULTS | TIMEOUT_RESULTS | {"FAIL"}


def rows(path):
    with path.open(encoding="utf-8", newline="") as source:
        return list(csv.DictReader(source, delimiter="\t"))


def check_current_checkpoint(fixture, mode, found):
    """Protect reviewed passes without changing inherited expectations."""
    manifest = ROOT / "ysh/d/qualification/accepted-cases-49ab211.tsv"
    entries = [item for item in rows(manifest)
               if item["fixture"] == fixture]
    if not entries:
        raise RuntimeError("No current checkpoint inventory for " + fixture)
    digest = hashlib.sha256((ROOT / fixture).read_bytes()).hexdigest()
    labels = {"native-osh" if mode == "osh" else "ysh-d", mode}
    fields = {"fixture", "case", "mode", "shell", "observed_result",
              "requirement", "fixture_sha256"}
    expected = {}
    for item in entries:
        if set(item) != fields or any(value is None for value in item.values()):
            raise RuntimeError("Malformed current checkpoint row for " + fixture)
        number = int(item["case"])
        if number < 0 or item["case"] != str(number):
            raise RuntimeError("Noncanonical current checkpoint case")
        if item["mode"] != mode or item["shell"] not in labels:
            raise RuntimeError("Current checkpoint shell/mode mismatch")
        if item["fixture_sha256"] != digest:
            raise RuntimeError("Fixture changed since current checkpoint: " + fixture)
        verdict = item["observed_result"]
        if verdict not in RESULT_LABELS or verdict in TIMEOUT_RESULTS:
            raise RuntimeError("Invalid current checkpoint verdict " + repr(verdict))
        policy = ("require-pass" if verdict == "pass" else
                  "observe-failure" if verdict == "FAIL" else "retain-allowance")
        if item["requirement"] != policy:
            raise RuntimeError("Invalid current checkpoint requirement")
        key = (number, item["shell"])
        if key in expected:
            raise RuntimeError("Duplicate current checkpoint case " + repr(key))
        expected[key] = item
    numbers = {number for number, _ in expected}
    if set(expected) != {(number, label) for number in numbers for label in labels}:
        raise RuntimeError("Unpaired current checkpoint inventory")
    if set(found) != set(expected):
        raise RuntimeError("Current case inventory changed in " + fixture +
                           "; missing=" + repr(sorted(set(expected) - set(found))) +
                           "; extra=" + repr(sorted(set(found) - set(expected))))
    regressions = []
    for key, item in expected.items():
        actual = found[key]
        if actual not in RESULT_LABELS:
            raise RuntimeError("Unknown current result " + repr(actual))
        if item["requirement"] == "observe-failure":
            continue
        allowed = {item["observed_result"], "pass"}
        if actual not in allowed:
            regressions.append((fixture, key[0], key[1],
                                item["observed_result"], actual))
    return regressions


def main():
    native = RESULTS / "native-osh"
    reference = ROOT / "bin/osh"
    if not native.is_file() or not reference.is_file():
        raise RuntimeError("The native OSH wrapper and actual Oils reference must exist")
    result_file = RESULTS / "shared-builtin-read.tsv"
    log_file = RESULTS / "shared-builtin-read.log"
    command = [
        "python2.7", str(ROOT / "test/sh_spec.py"),
        "-v", "--details", "--timeout=3",
        "--tmp-env", str(RESULTS / "tmp/shared-builtin-read"),
        "--path-env", str(ROOT / "spec/bin") + ":" + os.environ["PATH"],
        "--env-pair", "LC_ALL=C.UTF-8",
        "--env-pair", "LOCALE_ARCHIVE=" + os.environ.get("LOCALE_ARCHIVE", ""),
        "--env-pair", "OILS_GC_ON_EXIT=" + os.environ.get("OILS_GC_ON_EXIT", ""),
        "--env-pair", "REPO_ROOT=" + str(ROOT),
        "--env-pair", "LIB_YSH=" + str(ROOT / "stdlib/ysh"),
        "--tsv-output", str(result_file), FIXTURE, str(native), str(reference),
    ]
    env = os.environ.copy()
    env["PYTHONPATH"] = str(ROOT) + ":" + str(ROOT / "vendor")
    # A failed invocation must not reuse an earlier invocation's table.
    result_file.unlink(missing_ok=True)
    with log_file.open("w", encoding="utf-8", errors="replace") as log:
        status = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                stderr=subprocess.STDOUT, check=False).returncode
    if status not in (0, 1):
        raise RuntimeError("Original read harness infrastructure failure (exit {})".format(status))
    if not result_file.is_file():
        raise RuntimeError("Original spec harness produced no results (exit {})".format(status))
    records = rows(result_file)
    seen = {}
    for record in records:
        if set(record) != {"case", "shell", "result"} or any(value is None for value in record.values()):
            raise RuntimeError("malformed shared-read harness row")
        pair = (int(record["case"]), record["shell"])
        if pair[0] < 0 or record["case"] != str(pair[0]):
            raise RuntimeError("noncanonical shared-read harness case")
        if pair in seen:
            raise RuntimeError("duplicate case {}".format(pair))
        if record["result"] not in RESULT_LABELS:
            raise RuntimeError("unknown harness result " + repr(record["result"]))
        seen[pair] = record["result"]
    if {shell for _, shell in seen} != {"native-osh", "osh"}:
        raise RuntimeError("unexpected shared-read shell labels")
    native_cases = {case for case, shell in seen if shell == "native-osh"}
    reference_cases = {case for case, shell in seen if shell == "osh"}
    if not native_cases or native_cases != reference_cases:
        raise RuntimeError("original read fixture did not produce paired native/reference cases")
    regressions = check_current_checkpoint(FIXTURE, "osh", seen)
    counts = {}
    for label in ("native-osh", "osh"):
        verdicts = [seen[(case, label)] for case in sorted(native_cases, key=int)]
        counts[label] = (sum(v in MATCH_RESULTS for v in verdicts),
                         sum(v == "FAIL" for v in verdicts),
                         sum(v in TIMEOUT_RESULTS for v in verdicts))
    print("shared builtin-read: total={} D matched={} FAIL={} TIMEOUT={} "
          "reference matched={} FAIL={} TIMEOUT={} harness exit={}".format(
              len(native_cases), *counts["native-osh"], *counts["osh"], status))
    print("original fixture={}, results={}, transcript={}".format(
        FIXTURE, result_file.relative_to(ROOT), log_file.relative_to(ROOT)))
    # Existing failures stay visible. Current passes and the reference's
    # existing alternative must not regress; they have separate checkpoint rows.
    for entry in regressions:
        print("CURRENT CHECKPOINT REGRESSION {}:{} {} {} -> {}".format(*entry))
    return 1 if regressions or any(verdict in TIMEOUT_RESULTS for verdict in seen.values()) else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as error:
        print("shared-read: {}".format(error), file=sys.stderr)
        sys.exit(2)

