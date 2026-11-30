## oils_failures_allowed: 0

#### an extended glob in a declaration flag is rejected during evaluation
touch unittest.py
typeset -@(*.py) name
echo unreachable
## status: 1
## stdout-json: ""

#### assignment builtins reject extended globs in scalar initializers
touch target
export name=@(target|other)
echo unreachable
## status: 1
## stdout-json: ""

#### a matching extended glob cannot become a readonly variable name
touch target
readonly @(target|other)
echo unreachable
## status: 1
## stdout-json: ""

#### bare command prefixes and a dynamic builtin name retain assignment evaluation
touch target
prefix=command
operation=readonly
$prefix builtin "$operation" @(target|other)
echo unreachable
## status: 1
## stdout-json: ""

#### quoted glob text and positional array frames survive assignment evaluation
touch target
set -- 'first=words with spaces' 'second=literal *'
builtin export "$@"
value='@(target|other)'
command readonly unquoted=$value
builtin local direct='@(target|other)'
argv.py "$first" "$second" "$unquoted" "$direct"
## stdout: ['words with spaces', 'literal *', '@(target|other)', '@(target|other)']

#### declaration evaluation precedes assignment and keeps evaluated arm effects
trap 'printf "assigned=%s\n" "${assigned_before_failure:-none}"; test -f entered && echo arm-ran' EXIT
declare assigned_before_failure=set second=@($(touch entered)target)
## status: 1
## STDOUT:
assigned=none
arm-ran
## END

#### rejecting an expanded assignment operand precedes creating redirect files
trap 'test ! -e created && printf "redirect-untouched\n"' EXIT
export -@(*.py) name > created
## status: 1
## stdout: redirect-untouched

#### shell array initializers and unset still expand extended filenames
touch target_a target_b
declare -a matches=(@(target_a|target_b))
argv.py "${matches[@]}"
target_a=old
target_b=old
unset @(target_a|target_b)
argv.py "${target_a-unset}" "${target_b-unset}"
## STDOUT:
['target_a', 'target_b']
['unset', 'unset']
## END

#### parse-only assignment evaluation cannot run an extended glob arm
"$SH" -n -c 'typeset name=@($(touch entered)target)' >/dev/null
printf 'parse=%s\n' "$?"
test ! -e entered
## stdout: parse=0
