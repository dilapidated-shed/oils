## oils_failures_allowed: 0

#### selected defaults keep quoted fragments and split only unquoted bytes
argv.py X${v:-'a b'}Y ${v:-' '} ${v:-x 'y z'}
IFS=:
argv.py ${v:-one:two 'three:four'}
## STDOUT:
['Xa bY', ' ', 'x', 'y z']
['one', 'two three:four']
## END

#### globbing happens after selection and := stores the unexpanded word
touch bar.py foo.py 'a*.txt' ax.txt
argv.py ${v:-*.py} ${v:-'a*'}.txt
argv.py ${v:=*.py}
argv.py "$v" ${missing:-{a,b}}
## STDOUT:
['bar.py', 'foo.py', 'a*.txt']
['bar.py', 'foo.py']
['*.py', '{a,b}']
## END

#### parameter words own punctuation inside their delimiters
argv.py ${v:-# foo ; | > & ( done }; echo after
## STDOUT:
['#', 'foo', ';', '|', '>', '&', '(', 'done']
after
## END

#### quoted and unquoted defaults keep distinct condition patterns
[[ bar == ${v:-'b*'} ]] && echo wrong
[[ bar == ${v:-b*} ]] && echo unquoted
argv.py "${v:-@(one|two)}"
## STDOUT:
unquoted
['@(one|two)']
## END

#### a selected extended pattern runs substitutions before refusal
"$SH" -c 'echo ${v:-@($(touch arm)|x)$(touch tail)}' 2>/dev/null
echo "status=$?"
test -e arm && test -e tail && echo effects
## STDOUT:
status=1
effects
## END

#### unselected defaults stay lazy and their syntax is still checked
v=kept
argv.py ${v:-@($(touch dead)|x)}
test ! -e dead || exit 99
"$SH" -c 'v=kept; echo ${v:-@(x|y}' 2>/dev/null
echo "malformed=$?"
## STDOUT:
['kept']
malformed=2
## END

#### selected alternate, assign and error words reject extended globs
"$SH" -c 'v=kept; echo ${v:+@(one|two)}' 2>/dev/null
echo "alternate=$?"
"$SH" -c 'echo ${v:=@(one|two)}' 2>/dev/null
echo "assign=$?"
"$SH" -c 'echo ${v:?@(one|two)}' 2>/dev/null
echo "error=$?"
## STDOUT:
alternate=1
assign=1
error=1
## END

#### parse_at takes over leading @ even in an unused parameter word
"$SH" -O parse_at -c 'v=kept; echo ${v:-@(touch splice)}' 2>/dev/null
echo "leading=$?"
"$SH" -O parse_at -c 'echo ${v:- @($(touch pattern))}' 2>/dev/null
echo "after space=$?"
test ! -e splice && test -e pattern && echo effects
## STDOUT:
leading=2
after space=1
effects
## END

#### simple word evaluation uses default bytes without implicit globbing
touch bar.py foo.py
shopt -s simple_word_eval
argv.py ${v:-*.py} ${v:-} ${v:+x} ${v:-''}
## stdout: ['*.py', '', '']
