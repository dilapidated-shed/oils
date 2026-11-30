## oils_failures_allowed: 0

#### shortest and longest removal vectorize over sparse indexed arrays
a=(alpha-tail-tail pre-pre-beta '')
a[8]='pre-last-tail'
argv.py "${a[@]%@(tail|-tail|-tail-tail)}"
argv.py "${a[@]%%@(tail|-tail|-tail-tail)}"
argv.py "${a[@]#@(pre-|pre-pre-)}"
argv.py "${a[@]##@(pre-|pre-pre-)}"
## STDOUT:
['alpha-tail-', 'pre-pre-beta', '', 'pre-last-']
['alpha', 'pre-pre-beta', '', 'pre-last']
['alpha-tail-tail', 'pre-beta', '', 'last-tail']
['alpha-tail-tail', 'beta', '', 'last-tail']
## END

#### array boundaries survive unquoted splitting and outer concatenation
a=('pre-left:right' 'pre-tail' '')
IFS=:
argv.py ${a[@]#pre-}
argv.py ${a[*]#pre-}
argv.py "X${a[@]#pre-}Y"
argv.py "${a[*]#pre-}"
## STDOUT:
['left', 'right', 'tail']
['left', 'right', 'tail']
['Xleft:right', 'tail', 'Y']
['left:right:tail:']
## END

#### quoted star observes an empty IFS and quoted at preserves empty elements
a=('x-' 'x-α' 'x-β')
IFS=
argv.py "${a[*]#x-}" "${a[@]#x-}"
argv.py "${a[@]%?}" "${a[@]#?}"
## STDOUT:
['\xce\xb1\xce\xb2', '', '\xce\xb1', '\xce\xb2']
['x', 'x-', 'x-', '-', '-\xce\xb1', '-\xce\xb2']
## END

#### quote fragments inside the pattern retain literal wildcard characters
a=('pre*one' 'prextwo')
needle='pre*'
argv.py "${a[@]#'pre*'}" "${a[@]#"$needle"}" "${a[@]#pre*}"
## stdout: ['one', 'prextwo', 'one', 'prextwo', '*one', 'xtwo']

#### the evaluated pattern is shared across all elements
a=(pre-one pre-two pre-three)
argv.py "${a[@]#$(echo visit >> log; echo pre-)}"
cat log
## STDOUT:
['one', 'two', 'three']
visit
## END

#### associative values use the same removal and indexed operands remain scalar
declare -A values=(['left']=pre-one ['right']=pre-two)
printf '%s\n' "${values[@]#@(pre-)}" | sort
argv.py "${values['left']#pre-}" "${values['absent']#pre-}"
a=(x y)
a[7]=pre-last
argv.py "${a[-1]#pre-}" "${a[3]#pre-}"
## STDOUT:
one
two
['one', '']
['last', '']
## END

#### undefined array preserves its empty shape without nounset
argv.py "${missing[@]#$(echo visit >> log; echo pre-)}"
argv.py "${missing[*]#pre-}"
cat log
## STDOUT:
[]
['']
visit
## END

#### nounset rejects missing arrays before evaluating the pattern
"$SH" -c 'set -u; argv.py "${missing[@]#$(touch unexpected; echo pre-)}"' 2>/dev/null
echo "status=$?"
test ! -e unexpected && echo no-effect
## STDOUT:
status=1
no-effect
## END
