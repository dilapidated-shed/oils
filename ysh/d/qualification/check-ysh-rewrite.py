#!/usr/bin/env python3
"""Compare the native ysh-ify rules byte-for-byte with the retained reference."""

import argparse
from pathlib import Path
import subprocess
import tempfile


def observe(binary, cwd, source, *args):
    return subprocess.run(
        [binary, "--tool", "ysh-ify", *args],
        cwd=cwd, input=source, capture_output=True, timeout=10, check=False,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("--reference", type=Path, default=Path("bin/osh"))
    args = parser.parse_args()
    reference = args.reference.absolute()

    # Several pairs are retained from tools/ysh-ify-test.sh. Include exact
    # examples of its byte formatting, even when the output is a rough rewrite.
    sources = (
        b'# comment\necho one \\\n  two\n',
        b'ls && echo "$@" || die "foo"\n',
        b'echo "$1" "${foo}" "$(echo hi)" "__$(echo hi)__"\n',
        b'echo "$@" "$*" "$#" "$?" "$10" x$@ \\$raw\n',
        b'echo a\\bc "a\\$b" "`echo a`" `echo hi ${var}`\n',
        b'echo `{ echo hi; }` `(echo hi)`\n',
        b'echo ` echo hi  ` "`echo hi # comment\n`"\n',
        b'echo `echo "$@"` `echo "$?"` `echo "abc$((1+2))"`\n',
        b'echo `echo ~user` `echo {a,b}` `echo : >out 2>&1`\n',
        b'echo `echo "one $@ two"` `echo hi; x="abc"`\n',
        b'[ ! -z "$foo" ] || die; . "$script"\n',
        b'[ ] || die\na=\na=hello b=$variable c=$(hostname)\n',
        b'if [ "$foo" -eq 3 ]; then\n echo yes\nelif false; then\n echo no\nelse\n . other\nfi > out\n',
        b'while read \\\n  line; do\n echo "$line"\ndone\n',
        b'until false; do echo "$@"; done\n',
        b'for x in a b c \\\n  d e f; do\n echo "$x"\ndone\n',
        b'function example { echo "$1"; }\nexample ten\n',
        b'  f()\n  { echo hi; }\n',
        b'{ echo "$x"; echo bye; }; ( (echo hi; echo bye ) )\n',
        b'! printf "%s" "$x" | cat > "a file"\n',
        b'echo "$x" 2>&1 & echo "$y"\n',
        b'cat <<EOF # example\nhi $@ $#\nEOF\n',
        b"cat <<'EOF'\nliteral $@\nEOF\n",
        b'cat <<EOF\nEOF\n',
        b'case $var in a) echo "$var" ;; esac\n',
        b'case "${arg}" in (a|b) echo "$@";;& b) . x ;& c) false ;; esac\n',
        b'case "$var" in\n *)\n echo foo\n echo bar # no dsemi\nesac\n',
        b'case $a in r) case "$b" in t) echo "$@";; esac;; esac\n',
        b'case "$?" in a) :; esac\n',
        b'case $var in esac\n',
        b'# doc\nfor x\ndo\n echo "$x"\ndone\n',
        b'for x; do :; done\nfor y in z; do echo "$y"; done\n',
        b'declare "$@"\nlocal foo="$@"\ntypeset foo="$x"\n',
        b'for ((i=0;i<1;++i)); do echo "$i"; done\n',
    )
    ysh_sources = (
        b'proc p { echo "$@" }\nfunc f() { var x = 42; return (x) }\n',
        b'typed proc p { echo "$@" }\n',
        b'while (true) { echo "$@" }\nuntil (false) { echo "$@" }\n',
        b'while read line { echo "$line" }\n',
        b'for x in (1 ..= 3) { echo "$x" }\nfor x in a b { echo "$x" }\n',
        b'echo "$@" (1)\necho "$@" -- { echo "$@" }\n',
        b'case (1) { (1) { echo "$@" } }\n',
    )
    with tempfile.TemporaryDirectory() as work:
        osh = Path(work, "osh-d")
        osh.symlink_to(args.native.resolve())
        for source in sources:
            old = observe(reference, work, source)
            new = observe(osh, work, source)
            assert old.returncode == new.returncode == 0, (source, old, new)
            assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (source, old, new)

        for source in ysh_sources:
            old = observe(reference, work, source, "-o", "ysh:all")
            new = observe(osh, work, source, "-o", "ysh:all")
            assert old.returncode == new.returncode == 0, (source, old, new)
            assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (source, old, new)

        script = Path(work, "program.sh")
        script.write_bytes(b'touch unwanted; echo "$(touch unwanted)"\n')
        for flags in ((str(script),), ("-c", script.read_text())):
            old = observe(reference, work, b"", *flags)
            new = observe(osh, work, b"", *flags)
            assert old.returncode == new.returncode == 0, (old, new)
            assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (old, new)
            assert not Path(work, "unwanted").exists()

        for rejected in (b'echo earlier\nA=one cmd\n', b'echo earlier\nfor name; do echo "$name"; done\n',
                         b'echo `echo hi # final comment`\n',
                         b'echo earlier\ncat >out then-word\n', b'echo earlier\nif true; then\n'):
            result = observe(osh, work, rejected)
            assert result.returncode == 2 and not result.stdout and result.stderr, (rejected, result)
            assert not Path(work, "out").exists()
    print(f"ysh-ify matched {len(sources) + len(ysh_sources) + 2} pairs without executing the source")


if __name__ == "__main__":
    main()
