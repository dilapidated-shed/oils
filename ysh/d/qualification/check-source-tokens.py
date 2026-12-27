#!/usr/bin/env python3
"""Compare native token reports with the Python Grease CLI."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def observe(shell, directory, *args, stdin=b""):
    process = subprocess.run(
        [shell, "--tool", "tokens", *args],
        cwd=directory, input=stdin, capture_output=True, timeout=10,
    )
    return process.returncode, process.stdout, process.stderr


def validate(reference, native, directory, mode):
    source = '# heading\n  answer=42 echo "hello ${name}" \\\n  | cat ∨ echo elsewhere\n'
    path = directory / "input source.grease"
    path.write_text(source, encoding="utf-8")
    empty = directory / "empty source.grease"
    empty.write_bytes(b"")
    cases = [
        ("command", ("-c", source), b"", 0),
        ("stdin", (), source.encode("utf-8"), 0),
        ("file", (path,), b"", 0),
        ("empty command", ("-c", ""), b"", 0),
        ("empty stdin", (), b"", 0),
        ("empty file", (empty,), b"", 0),
        ("synthetic source", ("--location-str", "empty source", "-c", ""), b"", 0),
        ("quoted word", ("-c", "echo --flag='two words' r'a'"), b"", 0),
        ("noexec precedence", ("-n", "--ast-format", "none", "-c", "echo plain"), b"", 0),
        ("no evaluation", ("-c", "touch unwanted"), b"", 0),
        ("literal dollar", ("-c", 'echo "$"'), b"", 2 if mode == "ysh" else 0),
        ("redirect only", ("-c", ">unwanted"), b"", 0),
        ("interleaved redirects", ("-c", 'echo 2>&1 left >"unwanted" right'), b"", 0),
        ("redirects in pipeline", ("-c", "cat 2\\\n<file | echo {fd}>unwanted done"), b"", 0),
        ("combined output redirect", ("-c", "echo both &>>unwanted"), b"", 0),
        ("here string", ("-c", 'cat <<<"$word"'), b"", 0),
        ("command substitution", ("-c", "echo first\necho $(touch unwanted)"), b"", 0),
        ("redirect substitution", ("-c", "echo first\necho >$(touch unwanted)"), b"", 0),
        ("nested substitution", ("-c", '''echo "a $(echo $(touch unwanted) | cat) b"'''), b"", 0),
        ("process substitutions", ("-c", "echo <(touch unwanted) >(touch unwanted)"), b"", 0),
        ("here document", ("-c", "echo first\ncat <<EOF\ncontent\nEOF\n"), b"", 0),
        ("quoted document", ("-c", "cat <<-'A'\n\t$word\n\tA\n"), b"", 0),
        ("pipeline documents", ("-c", "cat <<A | cat <<B\n$(touch unwanted)\nA\n$word\nB\n"), b"", 0),
        ("empty document", ("-c", "cat 0<<EOF\nEOF\n"), b"", 0),
        ("default capture", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted)}\nEOF\n"), b"", 0),
        ("continued capture", ("-c", "cat <<-E\n\t${x:-$(echo a\n\t\t  touch unwanted\n\t)}!\n\tE\n"), b"", 0),
        ("quoted default", ("-c", "cat <<-'E'\n\t${x:-$(touch unwanted)}\n\tE\n"), b"", 0),
        ("brace words", ("-c", "echo path{1..3} {a,b} {fd_1} suffix{a}b"), b"", 0),
        ("backticks", ("-c", 'echo `touch unwanted` "a `echo \\$x` b"'), b"", 0),
        ("escaped backticks", ("-c", "echo `echo \\`touch unwanted\\``"), b"", 0),
        ("document backticks", ("-c", "cat <<EOF\n`touch unwanted`\nEOF\n"), b"", 0),
        ("subscript", ("-c", "echo ${x[i+1]}"), b"", 2 if mode == "ysh" else 0),
        ("subscript capture", ("-c", "echo ${x[$(touch unwanted)]}"), b"", 2 if mode == "ysh" else 0),
        ("dollar brackets", ("-c", "echo $[1+2]"), b"", 0),
        ("timed pipeline", ("-c", "time ! touch unwanted | cat"), b"", 0),
        ("function", ("-c", "commit_index() { echo $(touch unwanted); }"), b"", 0),
        ("redirected function", ("-c", "function run { touch unwanted; } >unwanted"), b"", 0),
        ("function capture", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; f() { echo hi; })}\nEOF\n"), b"", 0),
        ("case alternatives", ("-c", 'case "$x" in (a | b) touch unwanted ;& ?) echo second ;;& *) echo last ;; esac'), b"", 0),
        ("case in function", ("-c", 'f() { case "$x" in phone|c67) ;; *) touch unwanted ;; esac; }'), b"", 0),
        ("nested case", ("-c", 'case "$x" in\n (*) case "$y" in _|z*) echo other ;; esac ;;\nesac'), b"", 0),
        ("case subject", ("-c", 'case $(touch unwanted) in ("a b"|$(touch unwanted)) echo word ;; esac'), b"", 0),
        ("bare case", ("-c", "case x in x) touch unwanted ;; esac"), b"", 2 if mode == "ysh" else 0),
        ("compact braces", ("-c", "echo {} after {}"), b"", 0),
        ("closing bracket words", ("-c", "echo ] first] ]last | cat"), b"", 0),
        ("closing bracket in substitution", ("-c", "echo $(echo ]) >unwanted"), b"", 0),
        ("stray parenthesis", ("-c", "touch unwanted; echo )"), b"", 2),
        ("missing pipeline command", ("-c", "echo hi | )"), b"", 2),
        ("unexpected command", ("-c", "echo hi; )"), b"", 2),
        ("function body delimiter", ("-c", "f() { echo ); }"), b"", 2),
        ("trailing terminator spaces", ("-c", "if ! cat <<'E'\nx\nE  \t\r\n\nthen echo y; fi\n"), b"", 0),
        ("adjacent loop documents", ("-c", "while cat <<-A | cat <<B\n\tx\n\tA\ny\nB\ndo echo y; done\n"), b"", 0),
        ("last terminator", ("-c", "cat <<E\nx\nE"), b"", 0),
        ("negated capture", ("-c", "echo first\ncat <<EOF\n${x:-$(! touch unwanted)}\nEOF\n"), b"", 0),
        ("continued time keyword", ("-c", "time\\\n touch unwanted"), b"", 0),
        ("array in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; x=(a b))}\nEOF\n"), b"", 0),
        ("declared array in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; declare -a x=(a b))}\nEOF\n"), b"", 0),
        ("conditional in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; [[ -n $x ]])}\nEOF\n"), b"", 2 if mode == "ysh" else 0),
        ("empty and appended arrays", ("-c", 'x=() x+=(a b) x+=c'), b"", 0),
        ("array binding rejected", ("-c", "x=(a b) echo y"), b"", 2),
        ("array rows", ("-c", 'x=(\n foo\n # note\n "two words"\n) y=(c d)'), b"", 0),
        ("declared arrays", ("-c", 'declare -a x=("a b" "$x" $(touch unwanted)) y=(c d)'), b"", 0),
        ("keyed array", ("-c", 'a=([i]+=thing [3]="abc")'), b"", 2 if mode == "ysh" else 0),
        ("redirected array", ("-c", 'x=("a" $(touch unwanted)) >unwanted'), b"", 0),
        ("indexed assignment", ("-c", 'x[1+2]="$a" y+=b'), b"", 2 if mode == "ysh" else 0),
        ("function fd", ("-c", 'function f { touch unwanted; } 2>unwanted'), b"", 0),
        ("function here doc", ("-c", 'f() { touch unwanted; } <<EOF\n$@\nEOF\n'), b"", 0),
        ("arithmetic for", ("-c", "for ((i=0;i<3;i++)); do echo $i; done"), b"", 2 if mode == "ysh" else 0),
        ("arithmetic statement", ("-c", "(( x++ ))"), b"", 2 if mode == "ysh" else 0),
        ("subshell", ("-c", "echo first\n(touch unwanted)"), b"", 2 if mode == "ysh" else 0),
        ("background", ("-c", "echo first\ntouch unwanted &"), b"", 2 if mode == "ysh" else 0),
        ("joined default", ("-c", 'cat <<EOF\n${x:-"$(touch unwanted)" but more}\nEOF\n'), b"", 2 if mode == "ysh" else 0),
    ]
    if mode == "osh":
        cases.extend([
            ("shell loop", ("-c", 'for i in "a" "$b"; do continue; done'), b"", 0),
            ("case in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; case x in x) echo yes ;; esac)}\nEOF\n"), b"", 0),
            ("nested subscripts", ("-c", "echo ${x[1 ? 2 : 3]} ${x[${y[2]}]} ${x[0]:-$(touch unwanted)}"), b"", 0),
            ("array slices", ("-c", "echo ${x[@]: -1:2} ${x[0]:$j:1}"), b"", 0),
            ("arithmetic capture", ("-c", "echo $(echo $((1 + 2))) $((v[2] + 2#11))"), b"", 0),
            ("empty arithmetic clauses", ("-c", "for ((;;)); do break; done"), b"", 0),
            ("arithmetic nesting", ("-c", "for ((i=0; i<$(touch unwanted); ++i)); do (( n+=i )); done"), b"", 0),
            ("array key words", ("-c", 'declare -A x=([k]=a ["a b"]="$x" [$(touch unwanted)]=)'), b"", 0),
            ("conditional operators", ("-c", '[[ ! ( -n $x && "$x" == a* ) || 42 -ge 1 ]]'), b"", 0),
            ("conditional aliases", ("-c", '⟦ ¬ -n $x ∧ $x != b* ⟧'), b"", 0),
            ("conditional regex", ("-c", '[[ $x =~ ^(a|b)[$]$ ]]'), b"", 0),
            ("conditional capture", ("-c", '[[ -n $(touch unwanted) ]]'), b"", 0),
        ])
    if mode == "ysh":
        cases.extend([
            ("retired range", (), b"proc foo {\n  for i in (0 .. stop) { touch unwanted }\n}\n", 2),
            ("inclusive range", ("-c", "for i in (0 ..= stop) { touch unwanted }"), b"", 0),
            ("half-open range", ("-c", "for i in (0 ..< stop) { touch unwanted }"), b"", 0),
            ("nested command list", (), b"proc foo {\n  echo )\n}\n", 2),
            ("expression then bracket", ("-c", "echo $[len([1])] ] | cat"), b"", 0),
            ("place call", ("-c", "call &out->setValue(42)"), b"", 0),
            ("output place", ("-c", "read --all (&out)"), b"", 0),
            ("call comparison", ("-c", "call 1 > unwanted"), b"", 0),
            ("call bitwise", ("-c", "call 1 & 3 | 2"), b"", 0),
            ("case in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; case (x) { (1) { echo done } })}\nEOF\n"), b"", 0),
            ("word and expression arms", ("-c", "case (x) { (1) | (2) { touch unwanted } (else) { echo y } }"), b"", 0),
            ("word arms", ("-c", "case (x) { a | b { touch unwanted } }"), b"", 0),
            ("Eggex arm", ("-c", "case (x) { / d+ / { touch unwanted } }"), b"", 0),
            ("word array", ("-c", "var x = :| a b \"c\" $d $(touch unwanted) /foo |; var y = %(a \"b\" c); var z = :||"), b"", 0),
            ("multiline array", ("-c", "const x = :|\n  a\n  # notes\n  b\n|"), b"", 0),
            ("nested capture array", ("-c", "var x = :| \"a b\" $(echo hi | cat) $d |"), b"", 0),
            ("array in list", ("-c", "var xs = [ :|one two|, %(three) ]"), b"", 0),
            ("remainder", ("-c", "var x = 6 % (1+1)"), b"", 0),
            ("multiline command", ("-c", "... echo\n  a b\n  ;"), b"", 0),
            ("attribute", ("-c", "Package { version = \"3.3\" }"), b"", 0),
            ("bare lowercase attribute", ("-c", "haynode parent alice { age = 50 }"), b"", 2),
            ("constant attribute", ("-c", "haynode parent alice { const age = 50 }"), b"", 0),
            ("quoted prefix", ("-c", "echo \"foo\"*"), b"", 2),
            ("quoted middle", ("-c", "echo x\"fo\"q"), b"", 2),
            ("procedure", ("-c", "proc walk (x) { for i, v in @xs { break 1 } }"), b"", 0),
            ("declaration in capture", ("-c", "echo $(var x = 1;)"), b"", 0),
            ("missing separator", ("-c", "echo $(var x = 1)"), b"", 2),
            ("missing separator in default", ("-c", "echo first\ncat <<EOF\n${x:-$(touch unwanted; var r = 5)}\nEOF\n"), b"", 2),
            ("grouped signature", ("-c", "typed proc p(a, ...rest; x Int = 2; y = null; b Command) { return 2 }"), b"", 0),
            ("multiline function", ("-c", "func add(\n x Int, # arg\n y Int = 3\n) => Int { return (x + y) }"), b"", 0),
            ("range loop", ("-c", "for i in (1 ..= 3) { touch unwanted }"), b"", 0),
            ("splice", ("-c", "echo @(touch unwanted)"), b"", 0),
            ("multiline words", ("-c", '''echo """\n  $name\n  $(touch unwanted)\n  """'''), b"", 0),
            ("prefixed strings", ("-c", "echo r'''raw''' u'''\\u{3bc}''' b'''\\y61'''"), b"", 0),
            ("multiline expressions", ("-c", '''var x = $"""\n  foo "$a"\n  $[1 + 2]\n  """'''), b"", 0),
        ])
    for name, args, stdin, status in cases:
        expected = observe(reference, directory, *args, stdin=stdin)
        assert expected[0] == status, (mode, name, expected)
        actual = observe(native, directory, *args, stdin=stdin)
        assert actual == expected, (mode, name, actual, expected)
        assert not (directory / "unwanted").exists(), (mode, name)

    unsupported = (
        "echo first\nf() { cat; } <<E; touch unwanted\nok\nE\n",
        "echo first\nfunction f { cat; } <<E; touch unwanted\nok\nE\n",
    )
    for source in unsupported:
        expected = observe(reference, directory, "-c", source)
        assert expected[0] == 0 and expected[1], (mode, source, expected)
        status, stdout, stderr = observe(native, directory, "-c", source)
        assert status == 2 and not stdout and b"Token output is not yet translated" in stderr, (
            mode, source, status, stdout, stderr,
        )
        assert not (directory / "unwanted").exists(), (mode, source)
    return len(cases) + len(unsupported)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("--reference-bin-dir", type=Path, default=Path("bin"))
    args = parser.parse_args()
    binary = args.native.resolve()
    references = args.reference_bin_dir.resolve()
    with tempfile.TemporaryDirectory() as work:
        count = 0
        for mode in ("osh", "ysh"):
            directory = Path(work) / mode
            directory.mkdir()
            native = directory / (mode + "-d")
            native.symlink_to(binary)
            count += validate(references / mode, native, directory, mode)
    print(f"source tokens: {count} paired CLI cases passed")


if __name__ == "__main__":
    main()
