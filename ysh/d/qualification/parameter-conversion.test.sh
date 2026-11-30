## oils_failures_allowed: 0

#### Scalar quoting remains one argument and round trips through the shell
text="red 'blue' *"
argv.py ${text@Q} "${text@Q}"
eval "roundtrip=${text@Q}"
argv.py "$roundtrip"
plain='plain'
keyword='true'
nullword='null'
empty=''
argv.py "${plain@Q}" "${keyword@Q}" "${nullword@Q}" "${empty@Q}"
## STDOUT:
["$'red \\'blue\\' *'", "$'red \\'blue\\' *'"]
["red 'blue' *"]
['plain', "'true'", "'null'", "''"]
## END

#### Quoting preserves control bytes and Unicode
text=$'line\n\tend\\'
unicode='αβ'
argv.py "${text@Q}" "${unicode@Q}"
eval "roundtrip=${text@Q}"
test "$roundtrip" = "$text" && echo roundtrip
## STDOUT:
["$'line\\n\\tend\\\\'", "'\xce\xb1\xce\xb2'"]
roundtrip
## END

#### Quoted sparse arrays keep frames and unquoted arrays split with IFS
items=([2]='two parts' [7]='' [11]='a:b')
IFS=:
argv.py "${items[@]@Q}" "${items[*]@Q}"
argv.py ${items[@]@Q}
argv.py before${items[*]@Q}after
ref='items[@]'
argv.py "${!ref@Q}"
## STDOUT:
["'two parts'", "''", "'a:b'", "'two parts':'':'a:b'"]
["'two parts'", "''", "'a", "b'"]
["before'two parts'", "''", "'a", "b'after"]
["'two parts'", "''", "'a:b'"]
## END

#### Indirect attributes read flags from the reference binding
target=value
readonly target
export target
ref=target
argv.py "${target@a}" "${!ref@a}" "${?@a}"
readonly ref
argv.py "${!ref@a}"
export ref
argv.py "${!ref@a}"
## STDOUT:
['rx', '', '']
['r']
['rx']
## END

#### Array type survives both indexing and indirection in attribute conversion
items=([3]=three [6]=six)
readonly items
export items
argv.py "${items@a}" "${items[3]@a}" "${items[2]@a}" "${items[@]@a}"
declare -A keyed=(['name']=value ['two words']=again)
readonly keyed
argv.py "${keyed[@]@a}" "${keyed['name']@a}"
ref="keyed['name']"
argv.py "${!ref@a}"
readonly ref
argv.py "${!ref@a}"
## STDOUT:
['arx', 'arx', 'arx', 'arx', 'arx']
['Ar', 'Ar', 'Ar']
['A']
['Ar']
## END

#### Unset scalars, empty scalars and whole arrays keep their separate meanings
empty=''
argv.py "${none@Q}" "${empty@Q}" "${none@P}" "${none@a}"
argv.py "${none[@]@Q}" "${none[*]@Q}"
argv.py "${none[@]@P}" "${none[*]@P}"
argv.py "${none[@]@a}" "${none[*]@a}"
items=()
declare -A keyed=()
argv.py "${items@a}" "${items[@]@a}" "${items[*]@a}" "${items@Q}" "${items[@]@Q}"
argv.py "${keyed@a}" "${keyed[@]@P}" "${keyed[*]@P}" "${keyed@Q}" "${keyed[@]@Q}"
## STDOUT:
['', "''", '', '']
['']
['']
['']
['a', '', '']
['A', '', '']
## END

#### Nounset rejects conversions of undefined scalars and arrays
set -u
(argv.py "${none@Q}") 2>/dev/null
echo q:$?
(argv.py "${none[@]@P}") 2>/dev/null
echo p:$?
(argv.py "${none[*]@a}") 2>/dev/null
echo a:$?
ref=none
(argv.py "${!ref@Q}") 2>/dev/null
echo indirect:$?
## STDOUT:
q:1
p:1
a:1
indirect:1
## END

#### Positional parameters support all three conversions
set -- a 'b:c' ''
IFS=:
ref=@
argv.py "${1@Q}" "${2@Q}" "${@@Q}" "${*@Q}"
argv.py "${@@a}" "${*@a}" "${!ref@a}" "${?@a}"
argv.py "${@@P}" "${*@P}"
## STDOUT:
['a', "'b:c'", 'a', "'b:c'", "''", "a:'b:c':''"]
['a', 'a', 'a', 'a:a:a', 'a', 'a', 'a', '']
['a', 'b:c', '', 'a:b:c:']
## END

#### Prompt expansion decodes escapes before substituting words
prompt='\[hi\] \s ${name} $(printf marker) \100 \e\n'
name='two words'
argv.py "${prompt@P}"
argv.py ${prompt@P}
ref=prompt
argv.py "${!ref@P}"
items=('$name' '\s' '')
IFS=:
argv.py "${items[@]@P}" "${items[*]@P}"
## STDOUT:
['hi osh two words marker @ \x1b\n']
['hi', 'osh', 'two', 'words', 'marker', '@', '\x1b']
['hi osh two words marker @ \x1b\n']
['two words', 'osh', '', 'two words:osh:']
## END

#### Prompt command substitution runs once and can see the previous status
prompt='rc=$? $(printf once >> prompt-effect; printf command)'
false
argv.py "${prompt@P}"
cat prompt-effect
echo
## STDOUT:
['rc=1 command']
once
## END

#### Prompt expansion leaves the enclosing assignment with the incoming status
prompt='status=$? $(exit 42):$?'
false
rendered="${prompt@P}"
argv.py "$rendered" "$?"
## stdout: ['status=1 :42', '1']

#### Literal brace syntax is carried through conversion as data
literal='a{b,c} [x] foo* $(no) `no`'
argv.py ${literal@Q} "${literal@Q}"
plain='a{b,c}'
argv.py ${plain@P} "${plain@P}"
declare -A keyed=(['k']='{braces}')
argv.py "${keyed['k']@Q}" "${keyed['k']@P}"
## STDOUT:
["'a{b,c} [x] foo* $(no) `no`'", "'a{b,c} [x] foo* $(no) `no`'"]
['a{b,c}', 'a{b,c}']
["'{braces}'", '{braces}']
## END
