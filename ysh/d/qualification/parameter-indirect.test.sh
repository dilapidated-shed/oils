## oils_failures_allowed: 0

#### Scalar indirection resolves one name and preserves the resulting word
ref=target
target='one two'
argv.py "${!ref}" ${!ref} "${!ref:-fallback}" "${!ref:4:3}"
target=ref
argv.py "${!ref}"
## STDOUT:
['one two', 'one', 'two', 'one two', 'two']
['ref']
## END

#### Indirect assignment mutates the target and evaluates its fallback lazily
ref=target
target=''
probe=0
argv.py "${!ref:=two words}" "${!ref:=$((probe+=1))}" "$ref" "$target" "$probe"
ref='items[2]'
items=(first)
argv.py "${!ref:=second item}" "${items[@]}"
## STDOUT:
['two words', 'two words', 'target', 'two words', '0']
['second item', 'first', 'second item']
## END

#### Indirect array targets preserve argument frames, joining and transforms
items=([2]='pre one' [9]='pre two' [20]='')
ref='items[@]'
joined='items[*]'
IFS=:
argv.py "left${!ref#pre }right"
argv.py "${!ref//pre /p:}" "${!joined//pre /p:}"
argv.py "${!ref:1:2}"
## STDOUT:
['leftone', 'two', 'right']
['p:one', 'p:two', '', 'p:one:p:two:']
['pre one', 'pre two']
## END

#### The source index is evaluated before resolving the reference
targets=(unused destination)
destination='resolved'
i=1
argv.py "${!targets[i++]}" "$i"
declare -A sources=(['with spaces']='destination')
key='with spaces'
argv.py "${!sources[$key]}"
## STDOUT:
['resolved', '2']
['resolved']
## END

#### Indirection accepts positional parameters and the positional array
set -- 'first item' '' third
ref='1'
argv.py "${!ref}"
ref='@'
argv.py "pre${!ref}post"
ref='*'
IFS=:
argv.py "${!ref}"
ref='?'
(exit 7)
argv.py "${!ref}"
## STDOUT:
['first item']
['prefirst item', '', 'thirdpost']
['first item::third']
['7']
## END

#### Array keys and names preserve positional and associative key boundaries
items=([12]=last [2]=first)
argv.py "${!items[@]}"
IFS=:
argv.py "${!items[*]}"
declare -A assoc=(['with space']=value)
argv.py "${!assoc[@]}"
name_z=ignore
name_a=ignore
argv.py "${!name_@}" "${!name_*}"
## STDOUT:
['2', '12']
['2:12']
['with space']
['name_a', 'name_z', 'name_a:name_z']
## END

#### Missing targets honor defaults and malformed references fail the command
set -u
ref=missing
argv.py "${!ref:-fallback}"
ref='bad name'
argv.py "${!ref:-fallback}" 2>/dev/null
printf 'invalid=%s\n' "$?"
## STDOUT:
['fallback']
invalid=1
## END

#### Associative targets resolve an explicitly quoted key
declare -A assoc=(['two words']=old)
ref="assoc['two words']"
argv.py "${!ref}" "${!ref//old/new}"
ref="assoc['new key']"
argv.py "${!ref:=assigned}" "${assoc['new key']}"
## STDOUT:
['old', 'new']
['assigned', 'assigned']
## END

#### Arithmetic options guard command substitution in a reference index
a=(zero one)
ref='a[$(printf 1)]'
(argv.py "${!ref}") 2>/dev/null
printf 'disabled=%s\n' "$?"
shopt -s eval_unsafe_arith
argv.py "${!ref}"
## STDOUT:
disabled=1
['one']
## END

#### Strict array policy rejects implicit decay on both sides
a=(name)
name=value
ref=a
shopt -s strict_array
(argv.py "${!a}") 2>/dev/null
printf 'source=%s\n' "$?"
(argv.py "${!ref}") 2>/dev/null
printf 'target=%s\n' "$?"
ref='a[0]'
argv.py "${!ref}"
## STDOUT:
source=1
target=1
['name']
## END

#### An invalid reference leaves assignments and redirections unapplied
stored=original
ref='target:=wrong'
stored=${!ref}
printf '<%s> <%s>\n' "$?" "$stored"
printf unexpected > "${!ref}"
printf 'redirect=%s\n' "$?"
argv.py "${target-unset}"
## STDOUT:
<1> <original>
redirect=1
['unset']
## END

#### A literal suffix can substitute a command after reference resolution
a=(one)
ref='a[0]'
argv.py "${!ref:+$(printf allowed)}"
ref='a[`printf 0`]'
(argv.py "${!ref}") 2>/dev/null
printf 'backtick=%s\n' "$?"
## STDOUT:
['allowed']
backtick=1
## END

#### Synthesized regex captures support indirect access and key queries
pattern='([a-z]+)([0-9]+)'
[[ ab12 =~ $pattern ]]
ref='BASH_REMATCH[@]'
argv.py "${!ref}" "${!BASH_REMATCH[@]}"
ref='BASH_REMATCH[2]'
argv.py "${!ref}"
## STDOUT:
['ab12', 'ab', '12', '0', '1', '2']
['12']
## END
