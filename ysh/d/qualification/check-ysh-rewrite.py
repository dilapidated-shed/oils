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
        b'echo earlier\nA=one cmd >out then-word\n',
        b'echo earlier\ncat >out then-word\n',
        b'echo >out "$@" plain 2>err last\n',
        b'echo >out first "$@" >out2; echo "$1"\n',
        b'cat 2>out "foo $@"; A=hi cmd\n',
        b'echo >out a <<E "$1"\n$@\nE\n',
        b'echo >out then-word <<E\nhello\nE\n',
        b'cat <<E a 2>out\nhi $@\nE\n',
        b'cat <<E >out\nfoo\nE\nA=two echo hi\n',
        b'cat <<E >out 2>err\nhi\nE\nA=x cmd\n',
        b'echo earlier\nfor name; do echo "$name"; done\n',
        b'if true; then for name; do echo "$name"; done; fi\n',
        b'echo f; for i; do foo "$@"; done; for x; do :; done\n',
        b'cat <<EOF >out\nhello\nEOF\n',
        b'cat <<A >out <<B\nfirst\nA\nsecond\nB\n',
        b'cat <<A >out <<B <f <<C\nA\nB\nC\n',
        b'cat <<A | cat <<B\nleft $@\nA\nright $#\nB\n',
        b'cat <<A | cat <<B\nA\nB\n',
        b'cat <<A; X=one echo "$@"\n$@\nA\n',
        b'cat <<A; cat <<B; echo "$@"\n$@\nA\n$#\nB\n',
        b'cat <<A & cat <<B\n$@\nA\n$#\nB\n',
        b'cat <<A && cat <<B | cat <<C\nfirst $@\nA\nsecond $#\nB\nthird $*\nC\n',
        b'cat <<A || echo "$@" | cat <<B\n$@\nA\n$#\nB\n',
        b"cat <<'L' >out | cat 3<<-R # hi\n$@\nL\n\t$#\n\tR\n",
        b'cat <<A 2>err 3<<B | cat <in <<C >out 3<<D\n$@\nA\n$#\nB\n$*\nC\nfour\nD\n',
        b'cat <<E >out # empty\nE\n',
        b'cat <<E >out 2>err\nfoo\nE\n',
        b"cat <<'A' 2>out <<B 3>&1\nfirst\nA\nsecond $@\nB\n",
        b'f() { echo "$@"; } >out\n',
        b'function f { touch unwanted; } 2>out\n',
        b'f() { echo "$@"; } <in >"$1"\necho "$@"\n',
        b'f() { echo "$@"; } <<E\n$@\nE\n',
        b'cat <<EOF\nabc\\\nEOF\n',
        b'A="$@\\\n" B="\\\n$@" cmd\n',
        b'cat <<A <<B\nabc\\\nA\n\\\nB\n',
        b'A=one cmd <in <<EOF\nhello\nEOF\n',
        b'echo earlier\nA=one cmd\n',
        b'A=one B="$@" [ "$x" ] >file\n',
        b'echo "a $@"; A=one . "$x"\n',
        b'while foo; do A= B=one cmd; done\n',
        b'A="\\$" cmd\n',
        b'cat <<A <<B\nfirst\nA\nsecond\nB\n',
        b'cat 3<<A 4<<\'B\' # header\nfirst $@\nA\nsecond $#\nB\necho "$@"\n',
        b'cat <<A <<B <<C\nA\nB\nC\n',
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
        b'cat <<EOF\n\\$@ $@ \\`echo\\` \\\\ \\" \\n $* $#\nEOF\n',
        b'cat <<EOF\nab\\\ncd $x\nEOF\n',
        b'cat <<EOF\n${x:-\\$@} $(echo \\$@) \\$# $#\nEOF\n',
        b'cat 3<<EOF\nhi $@\nEOF\n',
        b'cat {fd}<<EOF\nhi $@\nEOF\n',
        b'cat 3<<-EOF\n\thi $@\n\tEOF\n',
        b'cat <in <<EOF\nfoo\nEOF\n',
        b'cat >err 3<<EOF\n$@\nEOF\n',
        b'try echo "$@"\n',
        b'echo `echo \\$a` `echo \\"foo\\"` `echo a\\ b`\n',
        b'echo `echo \\`echo hi\\``\n',
        b'x=~\nx=~alice\nx=~/hi\nx=~alice/bin\nx=foo:~bob/bin\nx=foo~bar\nx=a/b\nx=foo-bar\nx=a+b\nx=*.txt\nx=a=b\n',
        b'x=~$y\nx=~/foo$y\nx=~:~other\nx=~:~b/~user\nx=~usr-1\nx=~usr_1\n',
        b'x=@(a|b)\nx=a@(b|c)\nx=@(a|b)c\n',
        b'a[1]="$@"\na[1]+=s\n',
        b'declare -a x=(one "$@")\nlocal a=(x y)\ntypeset -A y=([hello]=world)\n',
        b'declare -a a=("$@" b) b=(x y)\n',
        b'x=one:two\nx=foo?bar\nx=foo%bar\nx=**\nx=*\nx=\'foo\'\nx=foo\nx=.a-2.1\n',
        b'x=~for\nx=~9\nx=~0\nx=~12\nx=~123\nx=~...\nx=~a:~for\n',
        b'x={a,b}\nx=/tmp/{a,b}\nx=hello*world\n',
        b'echo `echo \\``\n',
        b'x=<(echo hi)\n',
        b'echo `echo "\\$@"` "`echo \\$@`"\n',
        b'x=a[2]\nx=foo@@@a\nx=##\nx=#\nx=###\nx=####\nx=$\n',
        b'echo $"$x" $"$@" $"abc $@" $"$#"\n',
    )
    ysh_sources = (
        b'proc p { echo "$@" }\nfunc f() { var x = 42; return (x) }\n',
        b'typed proc p { echo "$@" }\n',
        b'while (true) { echo "$@" }\nuntil (false) { echo "$@" }\n',
        b'while read line { echo "$line" }\n',
        b'for x in (1 ..= 3) { echo "$x" }\nfor x in a b { echo "$x" }\n',
        b'echo "$@" (1)\necho "$@" -- { echo "$@" }\n',
        b'case (1) { (1) { echo "$@" } }\n',
        b'try --allow-status-01 { echo "$@" }\n',
        b'echo """$@""" """$x""" """${x}""" """$(echo x)""" """$#""" """$*"""\n',
        b'echo $"""$@""" $"""$x""" $"""${x}""" $"""$(echo x)""" $"""$#""" $"""$*"""\n',
        b'echo """\n  $@ $x\n  ${arg:-$@}\n  """\n',
        b'echo """abc \\$@"""\n',
        b'echo """$(echo foo) $@"""\n',
    )
    with tempfile.TemporaryDirectory() as work:
        osh = Path(work, "osh-d")
        osh.symlink_to(args.native.resolve())
        for source in sources:
            old = observe(reference, work, source)
            new = observe(osh, work, source)
            assert old.returncode == new.returncode == 0, (source, old, new)
            assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (source, old, new)
            assert not set(Path(work).iterdir()) - {osh}, source

        for source in ysh_sources:
            old = observe(reference, work, source, "-o", "ysh:all")
            new = observe(osh, work, source, "-o", "ysh:all")
            assert old.returncode == new.returncode == 0, (source, old, new)
            assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (source, old, new)

        script = Path(work, "program.sh")
        scripts = (
            b'>out touch unwanted\n',
            b'echo >out $(touch unwanted) <in "$@"\n',
            b'cat <<E >out\n$(touch unwanted) $@\nE\necho "$@"\n',
            b'function f { touch unwanted; } 2>out\n',
            b'A=$(touch unwanted) cmd >out\n',
            b'cat >out <<A <<B\n$(touch unwanted)\nA\n$@\nB\n',
            b'cat <<A | cat <<B >out\n$(touch unwanted)\nA\n$#\nB\necho "$@"\n',
            b'touch unwanted; echo "$(touch unwanted)"\n',
            b'cat >out 3<<EOF\n$(touch unwanted) $@\nEOF\n'
            b'echo `touch unwanted`\n',
        )
        for source in scripts:
            script.write_bytes(source)
            for flags in ((str(script),), ("-c", script.read_text())):
                old = observe(reference, work, b"", *flags)
                new = observe(osh, work, b"", *flags)
                assert old.returncode == new.returncode == 0, (old, new)
                assert old.stdout == new.stdout and old.stderr == new.stderr == b"", (old, new)
                assert not Path(work, "unwanted").exists()
                assert not Path(work, "out").exists()

        for rejected in (b'echo earlier\nA=one cmd >out then-word >\n',
                         b'echo `echo hi # final comment`\n',
                         b'cat <<EOF >out\nunfinished\n',
                         b'cat <<A >out <<B\nfirst\nA\nunfinished\n',
                         b'cat <<A | cat <<B >out\n$(touch unwanted)\nA\nunfinished\n',
                         b'A=one cat <<A <<B\nfirst\nA\nunfinished\n',
                         b'echo "$@"\ncat 3<<EOF\nunfinished\n',
                         b'echo earlier\ncat >out then-word <\n', b'echo earlier\nif true; then\n'):
            result = observe(osh, work, rejected)
            assert result.returncode == 2 and not result.stdout and result.stderr, (rejected, result)
            assert not Path(work, "out").exists()
            assert not Path(work, "unwanted").exists()
    print(f"ysh-ify matched {len(sources) + len(ysh_sources) + 2 * len(scripts)} pairs without executing the source")


if __name__ == "__main__":
    main()
