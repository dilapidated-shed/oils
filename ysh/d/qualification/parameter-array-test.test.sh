## oils_failures_allowed: 0

#### whole-array conditions distinguish missing, empty and one empty element
argv.py "${absent[@]:+yes}" "${absent[@]:-none}"
a=()
argv.py "${a[@]:+yes}"
argv.py "${a[*]:+yes}"
a=('')
argv.py "${a[@]:+yes}" "${a[@]+yes}" "${a[@]:-empty}" "${a[@]-empty}"
## STDOUT:
['', 'none']
[]
['']
['', 'yes', 'empty', '']
## END

#### kept values preserve array word boundaries and unquoted splitting
a=('one text' 'two text')
argv.py left${a[@]-unused}right
argv.py "left${a[@]-unused}right"
shopt -s simple_word_eval
argv.py left${a[@]-unused}right
## STDOUT:
['leftone', 'text', 'two', 'textright']
['leftone text', 'two textright']
['leftone text', 'two textright']
## END

#### IFS is used for joining quoted star and testing its colon form
a=('' '')
IFS=
argv.py "${a[*]:-star}" "${a[@]:-at}"
argv.py ${a[*]:-star} ${a[@]:-at}
a=('a b' c)
IFS=:
argv.py "${a[*]-unused}" "${a[@]-unused}"
## STDOUT:
['star', '', '']
[]
['a b:c', 'a b', 'c']
## END

#### positional arrays choose alternate branch without joining quoted @
argv.py "${@:-missing}" "${*:-missing}"
set -- 'a b' c
IFS=:
argv.py "left${@:-unused}right" "left${*:-unused}right"
## STDOUT:
['missing', 'missing']
['lefta b', 'cright', 'lefta b:cright']
## END

#### selected defaults avoid nounset on empty and missing arrays
set -u
a=()
argv.py "${missing[@]:+yes}" "${missing[2]:-no}" "${a[2]:-none}"
argv.py "${a[@]+yes}"
## STDOUT:
['', 'no', 'none']
[]
## END

#### indexed defaults mutate the selected sparse element exactly once
a=([9]=nine)
i=2
argv.py ${a[i++]:=two words} "$i"
argv.py "${a[@]}" "${a[2]}" "${a[9]}"
## STDOUT:
['two', 'words', '3']
['two words', 'nine', 'two words', 'nine']
## END

#### a missing array does not run its syntactically valid arithmetic index
i=0
argv.py "${a[i++]:-fallback}" "$i"
argv.py "${a[i++]:=assigned}" "$i" "$a"
## STDOUT:
['fallback', '0']
['assigned', '0', 'assigned']
## END

#### associative defaults keep evaluated key identity and spaces
declare -A a=()
key='a key'
argv.py "${a[$key]:=assigned word}" "${a['a key']:-bad}" "${a[@]}"
## stdout: ['assigned word', 'assigned word', 'assigned word']

#### assigning a whole empty array in a conditional yields a scalar
a=()
argv.py ${a[@]:=hello world}
argv.py "$a" "${a[@]}"
## STDOUT:
['hello', 'world']
['hello world', 'hello world']
## END

#### readonly and special targets evaluate the selected word before refusal
"$SH" -c 'a=(); readonly a; echo ${a[1]:=$(touch array-effect; printf no)}' 2>/dev/null
echo "array=$?"
"$SH" -c 'echo ${@:=$(touch special-effect; printf no)}' 2>/dev/null
echo "special=$?"
test -e array-effect && test -e special-effect && echo effects
## STDOUT:
array=1
special=1
effects
## END

#### array error conditions lazily evaluate an explicit message
a=('assigned')
argv.py "${a[@]:?$(touch unused; printf absent)}"
test ! -e unused || exit 99
"$SH" -c 'a=(); echo "${a[@]:?$(touch message; printf absent)}"' 2>/dev/null
echo "empty=$?"
test -e message && echo effects
## STDOUT:
['assigned']
empty=1
effects
## END
