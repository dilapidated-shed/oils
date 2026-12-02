#!/usr/bin/env python3
"""Drive the unchanged inherited Python 2 harness from the host."""
import argparse
from collections import Counter
import csv
import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
QUALIFICATION = ROOT / "ysh/d/qualification"
BUILD = ROOT / "ysh/d/.build"
BASELINE = QUALIFICATION / "inherited-cases-native-2026-10-27.tsv"
BASELINE_SHA256 = "55dc05907218d5583e5ae7722d565e09003420f64a7892cda46a8c5ab7ed245c"
MANIFEST = QUALIFICATION / "accepted-cases-49ab211.tsv"
CHECKPOINT_RECEIPT = QUALIFICATION / "accepted-cases-49ab211.receipt.tsv"
MIGRATION = QUALIFICATION / "checkpoint-case-migration.tsv"
SHARED_FIXTURE = "spec/builtin-read.test.sh"
MATCH_RESULTS = frozenset(("pass", "ok", "ok-2", "ok-3", "ok-4", "BUG", "BUG-2", "N-I"))
RESULT_LABELS = MATCH_RESULTS | {"TIME", "FAIL"}
HISTORY_HEADER = ("fixture", "case", "mode", "october-21", "previous-754",
                  "previous-777", "previous-799", "previous-804", "recovered-846",
                  "candidate", "reference")
CHECKPOINT_HEADER = ("fixture", "case", "mode", "shell", "observed_result", "requirement",
                     "fixture_sha256")
RESULT_HEADER = ("case", "shell", "result")


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def read_tsv(path, columns):
    with path.open(newline="", encoding="utf-8") as stream:
        reader = csv.reader(stream, delimiter="\t", strict=True)
        header = next(reader, None)
        if header != list(columns):
            raise RuntimeError("Invalid TSV header in " + str(path))
        for line, values in enumerate(reader, 2):
            if len(values) != len(columns):
                raise RuntimeError(f"Malformed TSV record {path}:{line}")
            yield values


def put_tsv(path, columns, rows):
    with path.open("w", newline="", encoding="utf-8") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerow(columns)
        writer.writerows(rows)


def case_number(value):
    if not re.fullmatch(r"0|[1-9][0-9]*", value):
        raise RuntimeError("Noncanonical case number " + repr(value))
    return int(value)


def fixture_path(fixture):
    path = PurePosixPath(fixture)
    if str(path) != fixture or path.parts[:1] != ("spec",) or ".." in path.parts:
        raise RuntimeError("Invalid checkpoint fixture " + repr(fixture))
    return ROOT / path


def labels(mode):
    if mode == "osh":
        return "native-osh", "osh"
    if mode == "ysh":
        return "ysh-d", "ysh"
    raise RuntimeError("Unknown spec mode " + repr(mode))


def unique_pairs(records, name):
    pairs = {}
    for key, value in records:
        if key in pairs:
            raise RuntimeError(f"Duplicate {name} key {key!r}")
        pairs[key] = value
    return pairs


def read_checkpoint_receipt():
    with CHECKPOINT_RECEIPT.open(newline="", encoding="utf-8") as stream:
        fields = unique_pairs(csv.reader(stream, delimiter="\t", strict=True), "receipt")
    if (fields.get("schema") != "grease-d-accepted-case-checkpoint-v1" or
            fields.get("status") != "CHECKPOINT_PROPOSAL" or
            not re.fullmatch(r"[0-9a-f]{40}", fields.get("source_revision", ""))):
        raise RuntimeError("Invalid historical checkpoint receipt")
    for field in ("native_sha256", "inherited_results_sha256", "shared_read_results_sha256",
                  "manifest_sha256"):
        if not re.fullmatch(r"[0-9a-f]{64}", fields.get(field, "")):
            raise RuntimeError("Invalid historical checkpoint digest " + field)
    if fields["manifest_sha256"] != digest(MANIFEST):
        raise RuntimeError("Checkpoint manifest digest does not match its receipt")
    return fields


def migrate_cases(history, checkpoint, hashes, modes):
    """Map historical case identities explicitly when checked-in fixture bytes change."""
    if not MIGRATION.exists():
        return
    columns = ("previous_fixture", "previous_case", "fixture", "case", "mode", "fixture_sha256")
    moves = list(read_tsv(MIGRATION, columns))
    affected = {row[0] for row in moves if row[0]}
    new_fixtures = {row[2] for row in moves}
    if SHARED_FIXTURE in affected | new_fixtures:
        # The shared read entrypoint has a fixed public name and mode.
        if any(row[0] == SHARED_FIXTURE and row[2] != SHARED_FIXTURE or
               row[2] == SHARED_FIXTURE and row[0] not in ("", SHARED_FIXTURE) for row in moves):
            raise RuntimeError("Shared read must remain in its own qualification scope")
    if not affected <= set(checkpoint) or new_fixtures & (set(checkpoint) - affected):
        raise RuntimeError("Migration must explicitly map every case in affected fixtures")
    seen_old = set()
    new_history = {}
    new_checkpoint = {}
    new_hashes = {}
    new_modes = {}
    for old_fixture, old_case, fixture, case, mode, fixture_hash in moves:
        fixture_path(fixture)
        number = case_number(case)
        if new_hashes.setdefault(fixture, fixture_hash) != fixture_hash:
            raise RuntimeError("Mixed migrated fixture digests for " + fixture)
        if new_modes.setdefault(fixture, mode) != mode:
            raise RuntimeError("Mixed migrated modes for " + fixture)
        destination = new_checkpoint.setdefault(fixture, {})
        if old_fixture:
            previous = case_number(old_case)
            key = (old_fixture, previous)
            if key in seen_old:
                raise RuntimeError("Duplicate migration predecessor " + repr(key))
            seen_old.add(key)
            if modes[old_fixture] != mode:
                raise RuntimeError("Checkpoint migration changed shell mode")
            checks = {label: checkpoint[old_fixture][previous, label] for label in labels(mode)}
            if previous in history.get(old_fixture, {}):
                new_history.setdefault(fixture, {})[number] = history[old_fixture][previous]
        else:
            if old_case:
                raise RuntimeError("Migration addition has a previous case without a fixture")
            checks = dict.fromkeys(labels(mode), ("NOT_RECORDED", "observe-failure"))
        for label, requirement in checks.items():
            if (number, label) in destination:
                raise RuntimeError(f"Duplicate migration destination {fixture}:{number}")
            destination[number, label] = requirement
    original = {(fixture, number) for fixture in affected for number, _ in checkpoint[fixture]}
    if seen_old != original:
        raise RuntimeError("Migration leaves historical fixture cases unmapped")
    for fixture in affected:
        history.pop(fixture, None)
        del checkpoint[fixture], hashes[fixture], modes[fixture]
    history.update(new_history)
    checkpoint.update(new_checkpoint)
    hashes.update(new_hashes)
    modes.update(new_modes)


def load_checkpoint():
    receipt = read_checkpoint_receipt()
    if digest(BASELINE) != BASELINE_SHA256:
        raise RuntimeError("Historical October floor digest changed")
    history = {}
    modes = {}
    for row in read_tsv(BASELINE, HISTORY_HEADER):
        fixture, case, mode = row[:3]
        fixture_path(fixture)
        labels(mode)
        number = case_number(case)
        cases = history.setdefault(fixture, {})
        if number in cases or modes.setdefault(fixture, mode) != mode:
            raise RuntimeError("Duplicate historical case or mixed mode in " + fixture)
        cases[number] = tuple(row[-2:])
    checkpoint = {}
    fixture_hashes = {}
    counts = Counter()
    strict_passes = Counter()
    shared_alternatives = []
    for fixture, case, mode, shell, verdict, policy, fixture_hash in read_tsv(MANIFEST, CHECKPOINT_HEADER):
        if fixture not in history and fixture != SHARED_FIXTURE:
            raise RuntimeError("Orphan checkpoint fixture " + fixture)
        required_mode = "osh" if fixture == SHARED_FIXTURE else modes[fixture]
        if mode != required_mode or shell not in labels(mode):
            raise RuntimeError("Checkpoint shell/mode mismatch in " + fixture)
        modes[fixture] = mode
        if fixture_hashes.setdefault(fixture, fixture_hash) != fixture_hash:
            raise RuntimeError("Mixed checkpoint fixture hashes for " + fixture)
        if verdict not in RESULT_LABELS or verdict == "TIME":
            raise RuntimeError("Invalid historical checkpoint verdict " + repr(verdict))
        required = ("require-pass" if verdict == "pass" else
                    "observe-failure" if verdict == "FAIL" else "retain-allowance")
        if policy != required:
            raise RuntimeError("Invalid checkpoint requirement in " + fixture)
        key = (case_number(case), shell)
        cases = checkpoint.setdefault(fixture, {})
        if key in cases:
            raise RuntimeError("Duplicate checkpoint case " + repr(key))
        cases[key] = (verdict, policy)
        counts[policy] += 1
        is_shared = fixture == SHARED_FIXTURE
        is_candidate = shell == labels(mode)[0]
        if verdict == "pass":
            strict_passes[is_shared, is_candidate] += 1
        elif is_shared and not is_candidate and policy == "retain-allowance":
            shared_alternatives.append(verdict)
    if set(checkpoint) != set(history) | {SHARED_FIXTURE}:
        raise RuntimeError("Checkpoint and historical fixture inventories differ")
    totals = {"manifest_rows": sum(counts.values()), "fixtures": len(checkpoint),
              "require_pass_rows": counts["require-pass"],
              "retained_allowance_rows": counts["retain-allowance"],
              "observed_failure_rows": counts["observe-failure"],
              "inherited_candidate_pass": strict_passes[False, True],
              "inherited_reference_pass": strict_passes[False, False],
              "shared_read_candidate_pass": strict_passes[True, True],
              "shared_read_reference_pass": strict_passes[True, False],
              "shared_read_reference_alternative": ",".join(shared_alternatives)}
    for field, value in totals.items():
        if receipt.get(field) != str(value):
            raise RuntimeError("Checkpoint receipt count mismatch for " + field)

    migrate_cases(history, checkpoint, fixture_hashes, modes)
    for fixture, cases in checkpoint.items():
        path = fixture_path(fixture)
        if not path.is_file() or digest(path) != fixture_hashes[fixture]:
            raise RuntimeError("Fixture changed since checkpoint; explicit migration needed: " + fixture)
        engine_labels = labels(modes[fixture])
        numbers = {number for number, _ in cases}
        if numbers != set(range(len(numbers))) or set(cases) != {
            (number, shell) for number in numbers for shell in engine_labels
        }:
            raise RuntimeError("Incomplete checkpoint case inventory in " + fixture)
        if not set(history.get(fixture, {})) <= numbers:
            raise RuntimeError("Historical case disappeared from " + fixture)
    return history, checkpoint


def check_regressions(fixture, expected, found):
    regressions = []
    for (number, shell), (verdict, policy) in expected.items():
        actual = found[number, shell]
        if policy != "observe-failure" and actual not in (verdict, "pass"):
            regressions.append((fixture, number, shell, verdict, actual))
    return regressions


def read_results(path, expected_keys):
    if not path.is_file() or path.is_symlink():
        raise RuntimeError("Harness produced no fresh regular TSV: " + str(path))
    found = unique_pairs(
        (((case_number(case), shell), value)
         for case, shell, value in read_tsv(path, RESULT_HEADER)),
        "harness result",
    )
    for key, value in found.items():
        if value not in RESULT_LABELS:
            raise RuntimeError(f"Unknown harness result {value!r} for {key!r} in {path}")
        if value == "TIME":
            raise RuntimeError(f"Timed-out harness record for {key!r} in {path}")
    expected_keys = set(expected_keys)
    missing = expected_keys - found.keys()
    extra = found.keys() - expected_keys
    if missing or extra:
        raise RuntimeError(f"Wrong result inventory in {path}; missing={sorted(missing)!r}; extra={sorted(extra)!r}")
    return found


def prepare_aliases(directory, binary):
    # Original fixtures inspect $SH. Keep the working OSH/YSH sibling names.
    with tempfile.TemporaryDirectory(dir=directory) as staging:
        staging = Path(staging)
        for name in ("ysh-d", "native-ysh"):
            (staging / name).symlink_to(binary)
        wrapper = staging / "native-osh"
        wrapper.write_text(
            "#!/usr/bin/env bash\nexec -a osh-d " + shlex.quote(str(binary)) + ' "$@"\n',
            encoding="utf-8",
        )
        wrapper.chmod(0o755)
        for path in staging.iterdir():
            os.replace(path, directory / path.name)


class Run:
    def __init__(self, scope, output_dir=None, python2="python2.7"):
        self.scope = scope
        self.binary = BUILD / "ysh-d"
        if not self.binary.is_file() or not os.access(self.binary, os.X_OK):
            raise RuntimeError("D executable missing: " + str(self.binary))
        self.python2 = shutil.which(python2)
        if self.python2 is None:
            raise RuntimeError("Python 2 harness interpreter missing: " + python2)
        self.python2 = str(Path(self.python2).absolute())
        if output_dir is None:
            parent = BUILD / "qualification"
            parent.mkdir(parents=True, exist_ok=True)
            self.directory = Path(tempfile.mkdtemp(prefix=scope + "-", dir=parent))
        else:
            self.directory = Path(output_dir).absolute()
            self.directory.mkdir(parents=True)
        self.inputs = {}
        self.outputs = {}
        self.revision = self.git("rev-parse", "HEAD").decode().strip()
        self.tracked_diff = self.git("diff", "HEAD", "--binary")
        prepare_aliases(self.directory, self.binary)
        for path in (
            self.binary, Path(self.python2), Path(__file__),
            ROOT / "test/sh_spec.py", ROOT / "test/spec_lib.py",
            ROOT / "bin/osh", ROOT / "bin/ysh", ROOT / "bin/oils_for_unix.py",
        ):
            self.record_input(path)
        # The reference launcher resolves python2 separately from the harness.
        reference_python = shutil.which("python2", path=str(ROOT / "spec/bin") + ":" + os.environ["PATH"])
        if reference_python:
            self.record_input(Path(reference_python).absolute())
        version = ROOT / "_build/git-commit.txt"
        if version.is_file():
            self.record_input(version)
        for dependency in ("libc.so", "posix_.so", "line_input.so", "fanos.so", "fastfunc.so"):
            extension = ROOT / dependency
            if extension.is_file():
                self.record_input(extension)
        generated = ROOT / "_devbuild/gen"
        if generated.is_dir():
            for path in sorted(generated.glob("*.py")):
                self.record_input(path)
        print("Qualification output: " + str(self.directory), flush=True)

    @staticmethod
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=ROOT)

    def record_input(self, path):
        self.inputs.setdefault(path, digest(path))

    def record_output(self, path):
        self.outputs[path] = digest(path)

    def record_checkpoint(self):
        for path in (BASELINE, MANIFEST, CHECKPOINT_RECEIPT, MIGRATION):
            if path != MIGRATION or path.exists():
                self.record_input(path)

    def complete(self):
        if (self.git("rev-parse", "HEAD").decode().strip() != self.revision or
                self.git("diff", "HEAD", "--binary") != self.tracked_diff):
            raise RuntimeError("Git source changed during qualification")
        if not self.outputs:
            raise RuntimeError("Qualification produced no accepted output")
        rows = [("run", "schema", "grease-d-qualification-v1"),
                ("run", "status", "COMPLETE"),
                ("run", "scope", self.scope),
                ("run", "source_revision", self.revision),
                ("run", "tracked_diff_sha256", hashlib.sha256(self.tracked_diff).hexdigest())]
        if self.tracked_diff:
            diff = self.directory / "tracked-source.diff"
            diff.write_bytes(self.tracked_diff)
            self.record_output(diff)
        for kind, files, base in (("input_sha256", self.inputs, ROOT),
                                  ("result_sha256", self.outputs, self.directory)):
            for path, sha in sorted(files.items()):
                if digest(path) != sha:
                    raise RuntimeError("Qualification file changed during run: " + str(path))
                name = path.relative_to(base) if path.is_relative_to(base) else path
                rows.append((kind, str(name), sha))
        temporary = self.directory / ".receipt.tsv.partial"
        put_tsv(temporary, ("kind", "name", "value"), rows)
        os.replace(temporary, self.directory / "receipt.tsv")


def run_fixture(session, fixture, mode, expected_keys, stem=None):
    fixture_file = fixture_path(fixture)
    session.record_input(fixture_file)
    # Use the historical basename contract for log names.
    stem = stem or fixture_file.stem.removesuffix(".test")
    if stem in ("receipt", "paired-cases", "fixture-totals", "regressions",
                "reference-divergences", "current-regressions"):
        raise RuntimeError("Reserved result stem: " + stem)
    results = session.directory / (stem + ".tsv")
    log = session.directory / (stem + ".log")
    candidate, reference = labels(mode)
    command = [
        session.python2, str(ROOT / "test/sh_spec.py"),
        "-v", "--details", "--timeout=3",
        "--tmp-env", str(session.directory / "tmp" / stem),
        "--path-env", str(ROOT / "spec/bin") + ":" + os.environ["PATH"],
        "--env-pair", "LC_ALL=C.UTF-8",
        "--env-pair", "LOCALE_ARCHIVE=" + os.environ.get("LOCALE_ARCHIVE", ""),
        "--env-pair", "OILS_GC_ON_EXIT=" + os.environ.get("OILS_GC_ON_EXIT", ""),
        "--env-pair", "REPO_ROOT=" + str(ROOT),
        "--env-pair", "LIB_YSH=" + str(ROOT / "stdlib/ysh"),
        "--tsv-output", str(results),
        fixture, str(session.directory / candidate), str(ROOT / "bin" / reference),
    ]
    env = {**os.environ, "PYTHONPATH": str(ROOT) + ":" + str(ROOT / "vendor")}
    with log.open("xb") as output:
        status = subprocess.run(command, cwd=ROOT, env=env, stdout=output,
                                stderr=subprocess.STDOUT, check=False).returncode
    if status not in (0, 1):
        raise RuntimeError(f"Harness infrastructure failure (exit {status}); see {log}")
    found = read_results(results, expected_keys)
    if status != int("FAIL" in found.values()):
        raise RuntimeError(f"Harness exit {status} disagrees with the assertion results; see {log}")
    session.record_output(results)
    session.record_output(log)
    return found, status


def run_inherited(session, only_fixture):
    session.record_checkpoint()
    history, checkpoint = load_checkpoint()
    fixtures = sorted(set(checkpoint) - {SHARED_FIXTURE})
    if only_fixture:
        if only_fixture not in fixtures:
            raise RuntimeError("Unknown fixture: " + only_fixture)
        fixtures = [only_fixture]
    for fixture in fixtures:
        session.record_input(fixture_path(fixture))
    current = []
    failures = []
    summaries = []
    reference_divergences = []
    regressions = []
    totals = Counter()
    fields = ("candidate-matched", "reference-matched", "candidate-failed", "reference-failed")
    for fixture in fixtures:
        expected = checkpoint[fixture]
        mode = "osh" if any(label == "native-osh" for _, label in expected) else "ysh"
        candidate, reference = labels(mode)
        found, status = run_fixture(session, fixture, mode, expected)
        regressions.extend(check_regressions(fixture, expected, found))
        numbers = sorted(number for number, shell in found if shell == candidate)
        counts = Counter()
        for number in numbers:
            before_d, before_ref = history.get(fixture, {}).get(number, ("NOT_RECORDED",) * 2)
            actual_d, actual_ref = found[number, candidate], found[number, reference]
            passed_d, passed_ref = actual_d in MATCH_RESULTS, actual_ref in MATCH_RESULTS
            counts["candidate-matched" if passed_d else "candidate-failed"] += 1
            counts["reference-matched" if passed_ref else "reference-failed"] += 1
            if before_d == "pass" and not passed_d:
                failures.append((fixture, number, before_d, actual_d))
            if before_ref != "NOT_RECORDED" and (before_ref == "pass") != passed_ref:
                reference_divergences.append((fixture, number, before_ref, actual_ref))
            current.append((fixture, number, mode, before_d, actual_d, before_ref, actual_ref))
        summaries.append((fixture, mode, len(numbers), *(counts[key] for key in fields), status))
        totals.update(counts)
        print(f"{fixture}: D {counts['candidate-matched']}/{len(numbers)}, "
              f"reference {counts['reference-matched']}/{len(numbers)}, harness exit {status}", flush=True)

    def save(name, columns, rows):
        path = session.directory / name
        put_tsv(path, columns, rows)
        session.record_output(path)

    save("paired-cases.tsv",
         ("fixture", "case", "mode", "oct27-candidate", "oct31-candidate",
          "oct27-reference", "oct31-reference"), current)
    save("fixture-totals.tsv", ("fixture", "mode", "cases", *fields, "harness-exit"), summaries)
    save("regressions.tsv", ("fixture", "case", "previous", "current"), failures)
    save("reference-divergences.tsv", ("fixture", "case", "previous", "current"),
         reference_divergences)
    save("current-regressions.tsv", ("fixture", "case", "shell", "required", "current"), regressions)
    print("TOTAL cases=" + str(len(current)) + " " + " ".join(f"{key}={totals[key]}" for key in fields))
    print("REGRESSIONS " + str(len(failures)))
    print("CURRENT_CHECKPOINT_REGRESSIONS " + str(len(regressions)))
    lost_reference = [entry for entry in reference_divergences
                      if entry[2] == "pass" and entry[3] == "FAIL"]
    for fixture, number, shell, before, after in regressions:
        print(f"CURRENT CHECKPOINT REGRESSION {fixture}:{number} {shell} {before} -> {after}")
    if failures or lost_reference or regressions:
        return 1
    if only_fixture is None:
        legacy = BUILD / "inherited-spec"
        legacy.mkdir(exist_ok=True)
        prepare_aliases(legacy, session.binary)
    session.complete()
    return 0


FOCUSED_SUITES = {
    "compgen": (11, ("native-osh", "osh")),
    "word-eval": (66, ("native-osh", "osh")),
    "startup-eval": (11, ("ysh-d", "ysh")),
}
FOCUSED_COMPARISON = re.compile(
    r"compare ((?:spec|ysh/d/qualification)/[a-z0-9][a-z0-9_-]*\.test\.sh)"
    r" (0|[1-9][0-9]*)(?:-(0|[1-9][0-9]*))?"
    r" ([a-z0-9][a-z0-9-]*) ([1-9][0-9]*)"
)


def run_focused(session, suite, python2):
    """Run the Grease wrapper and independently qualify its fresh tables."""
    comparison_count, labels = FOCUSED_SUITES[suite]
    script = ROOT / "ysh/d/qualification" / ("qualify-" + suite + ".grease")
    session.record_input(script)
    expected = {}
    for line in script.read_text(encoding="utf-8").splitlines():
        if not re.match(r"^\s*compare(?:\s|$)", line):
            continue
        match = FOCUSED_COMPARISON.fullmatch(line)
        if match is None:
            raise RuntimeError(f"Invalid focused comparison in {script}: {line!r}")
        fixture, first, last, name, count = match.groups()
        if name == "receipt":
            raise RuntimeError("Reserved focused result stem: " + name)
        start, stop = int(first), int(last or first)
        if stop < start or (stop - start + 1) * len(labels) != int(count):
            raise RuntimeError(f"Inconsistent focused case range for {name} in {script}")
        path = session.directory / (name + ".tsv")
        if path in expected:
            raise RuntimeError(f"Duplicate focused result name: {name}")
        session.record_input(ROOT / fixture)
        expected[path] = {(case, label) for case in range(start, stop + 1)
                          for label in labels}
    if len(expected) != comparison_count:
        raise RuntimeError(f"Focused comparison inventory changed in {script}: "
                           f"expected {comparison_count}, found {len(expected)}")
    if any(session.directory.glob("*.tsv")):
        raise RuntimeError(f"Focused output directory already contains result tables: "
                           f"{session.directory}")

    env = os.environ.copy()
    env.update(
        D_QUALIFICATION_OUTPUT=str(session.directory),
        D_QUALIFICATION_PYTHON2=str(python2),
        D_QUALIFICATION_YSH=str(session.directory / "ysh-d"),
    )
    log = session.directory / "grease.log"
    with log.open("wb") as output:
        process = subprocess.run([session.binary, script], cwd=ROOT, env=env,
                                 stdout=output, stderr=subprocess.STDOUT)
    session.record_output(log)
    if process.returncode != 0:
        raise RuntimeError(f"Focused Grease wrapper {suite} exited "
                           f"{process.returncode}; see {log}")

    actual = set(session.directory.glob("*.tsv"))
    if actual != set(expected):
        missing = sorted(path.name for path in expected.keys() - actual)
        extra = sorted(path.name for path in actual - expected.keys())
        raise RuntimeError(f"Focused table inventory changed for {suite}: "
                           f"missing={missing}; extra={extra}; see {log}")
    for path, keys in expected.items():
        observed = read_results(path, keys)
        for (case, shell), result in observed.items():
            if result != "pass":
                raise RuntimeError(f"Focused {suite} {path.name} case {case} "
                                   f"on {shell}: expected pass, got {result}; see {log}")
        session.record_output(path)
    print(f"Focused {suite}: {len(expected)} tables, "
          f"{sum(len(keys) for keys in expected.values())} strict passes; see {log}",
          flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--python2", default="python2.7")
    parser.add_argument("--output-dir", type=Path, help="fresh evidence directory")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--fixture", help="run one unchanged inherited fixture")
    scope.add_argument("--focused", choices=tuple(FOCUSED_SUITES))
    args = parser.parse_args()
    name = args.focused or ("fixture-" + Path(args.fixture).stem if args.fixture else "full")
    session = Run(name, args.output_dir, args.python2)
    if args.focused:
        run_focused(session, args.focused, session.python2)
        session.complete()
        return 0
    return run_inherited(session, args.fixture)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, RuntimeError, csv.Error, subprocess.CalledProcessError) as error:
        print("inherited-spec: " + str(error), file=sys.stderr)
        sys.exit(2)
