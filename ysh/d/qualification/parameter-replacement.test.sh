## oils_failures_allowed: 0

#### quoted pattern and replacement preserve literal spaces, slashes and ampersands
subject='/a/b'
needle='/a'
replacement='line (literal) & /'
result=${subject/"$needle"/"$replacement"}
printf '<%s>\n' "$result"
## stdout: <line (literal) & //b>

#### global replacement evaluates its two words once before matching
x=aa
x=${x//$(printf p >> effects; printf a)/$(printf r >> effects; printf x)}
printf '<%s> <%s>\n' "$x" "$(cat effects)"
## stdout: <xx> <pr>

#### both operand words run when there is no match
x=aa
x=${x/$(printf p >> effects; printf z)/$(printf r >> effects; printf x)}
printf '<%s> <%s>\n' "$x" "$(cat effects)"
## stdout: <aa> <pr>

#### empty anchors insert at the boundaries and empty global patterns do nothing
x=abc
printf '<%s>\n' "${x/#/P}" "${x/%/S}" "${x//$missing/unused}"
## STDOUT:
<Pabc>
<abcS>
<abc>
## END

#### parse-only replacement leaves pattern and replacement commands unevaluated
"$SH" -n -c 'x=abc; echo ${x/$(touch pattern-effect)/$(touch replacement-effect)}' >/dev/null
echo "status=$?"
test ! -e pattern-effect && test ! -e replacement-effect && echo no-effects
## STDOUT:
status=0
no-effects
## END

#### Sparse indexed replacement preserves quoted array arguments and empty elements
a=([2]='a a' [7]=aa [9]='')
argv.py "left${a[@]//a/x}right"
IFS=:
argv.py "${a[*]//a/x}"
argv.py "${a[7]/a/x}"
## STDOUT:
['leftx x', 'xx', 'right']
['x x:xx:']
['xa']
## END

#### Positional and associative replacement use the same pattern modes
set -- 'a a' '' b
argv.py "${@//a/z}"
IFS=:
argv.py "${*/%/!}"
declare -A a=([word]=ab)
argv.py "${a[@]/#a/z}" "${a['word']/%b/z}"
## STDOUT:
['z z', '', 'b']
['a a!:!:b!']
['zb', 'az']
## END

#### Array replacement evaluates each operand once including for an empty array
a=(aa a '')
argv.py "${a[@]//$(printf p >> effects; printf a)/$(printf r >> effects; printf x)}"
empty=()
argv.py "${empty[@]//$(printf P >> effects; printf a)/$(printf R >> effects; printf x)}"
cat effects
echo
## STDOUT:
['xx', 'x', '']
[]
prPR
## END
