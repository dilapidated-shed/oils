## oils_failures_allowed: 0

#### shortest and longest removals keep the unmatched prefix or suffix
x=foobarfoo
printf '<%s>\n' "${x%@(foo|barfoo)}" "${x%%@(foo|barfoo)}"
printf '<%s>\n' "${x#@(foo|foobar)}" "${x##@(foo|foobar)}"
## STDOUT:
<foobar>
<foo>
<barfoo>
<foo>
## END

#### pattern argument whitespace, quotes, and no-match results
x='abc cats'
printf '<%s>\n' "${x% @(cat|cats)}" "${x% @(dog|dogs)}"
x='foo()'
printf '<%s>\n' "${x%*(foo|bar)'()'}" "${x%%*(foo|bar)'()'}"
x='a@(cat|cats)'
printf '<%s>\n' "${x%'@(cat|cats)'}"
## STDOUT:
<abc>
<abc cats>
<foo>
<>
<a>
## END

#### removals use scalar variables and command substitution in their arms
set -- foobar
part=foo
x=foobarfoo
printf '<%s>\n' "${1#@($part|zap)}"
printf '<%s>\n' ${x%%@($(printf barfoo)|foo)}
## STDOUT:
<bar>
<foo>
## END

#### case-sensitive pattern removal and UTF-8 matching
shopt -s nocasematch
x=FooBar
printf '<%s>\n' "${x#@(foo)}"
x='μaβ'
printf '<%s>\n' "${x#@(μ|β)}" "${x%@(μ|β)}"
## STDOUT:
<FooBar>
<aβ>
<μa>
## END

#### parse_at rejects a leading command splice before any execution
"$SH" -O parse_at -c 'x=foobar; echo "${x#@(touch marker; echo foo)}"' >/dev/null 2>&1
echo leading=$?
test ! -e marker
echo no-marker=$?
shopt -s parse_at
x=pre-foobar
printf '<%s>\n' "${x#pre-@(foo|bar)}"
## STDOUT:
leading=2
no-marker=0
<bar>
## END

#### extended pattern replacement parses but only evaluates its pattern
code='x=foo.py; echo ${x//@($(echo pattern >&2; echo foo.py)|a/b)/$(echo replacement >&2; echo Z)}'
"$SH" -n -c "$code" >/dev/null 2>parse-errors
echo parse=$?
test ! -s parse-errors
echo quiet=$?
"$SH" -c "$code" >output 2>errors
echo replace=$?
test ! -s output
echo no-output=$?
grep -x 'pattern' errors
grep -x 'replacement' errors >/dev/null
echo replacement-ran=$?
## STDOUT:
parse=0
quiet=0
replace=1
no-output=0
pattern
replacement-ran=1
## END
