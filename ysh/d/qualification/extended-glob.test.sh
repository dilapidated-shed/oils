## oils_failures_allowed: 0

#### parse_at distinguishes patterns, command splices and the comma alias
touch one.txt
argv.py @(*.txt)
shopt -s parse_at
argv.py @(printf 'captured\n')
[[ captured == @(printf 'captured\n') ]] && echo condition-splice
[[ one == ,(one|two) ]] && echo condition-pattern
[[ pre-one == pre-@(one|two) ]] && echo joined-pattern
case one in
  ,(one|two)) echo case-pattern ;;
esac
## STDOUT:
['one.txt']
['captured']
condition-splice
condition-pattern
joined-pattern
case-pattern
## END

#### a leading splice must consume the word while a joined pattern can have a suffix
"$SH" -O parse_at -n -c 'echo @(echo x)y' >/dev/null 2>&1
echo "splice=$?"
"$SH" -O parse_at -n -c 'echo x@(x)y' >/dev/null 2>&1
echo "pattern=$?"
## STDOUT:
splice=2
pattern=0
## END

#### a joined pattern is rejected at runtime under simple word evaluation
"$SH" -O parse_at -O simple_word_eval -n -c 'echo x@(one|two)' >/dev/null
echo "syntax=$?"
shopt -s parse_at simple_word_eval
echo before; echo x@(one|two)
## status: 1
## STDOUT:
syntax=0
before
## END

#### nesting keeps the alternatives inside the word and the command pipe outside
touch pre-one.txt pre-two.txt pre-other.txt
choice=one
argv.py pre-@("$choice"|t?(w)o).txt | sed 's/^/matched: /'
echo tail
## STDOUT:
matched: ['pre-one.txt', 'pre-two.txt']
tail
## END

#### quoting and expansion determine which pattern bytes are operators
[[ '*' == @('*'|literal) ]] && echo quoted
[[ anything == @('*'|literal) ]] || echo wildcard-was-literal
choice='w*'
[[ word == @($choice|literal) ]] && echo expanded
[[ word == @("$choice"|literal) ]] || echo quoted-expansion
shopt -s nocasematch
[[ ABC == @(abc|other) ]] && echo case-insensitive
## STDOUT:
quoted
wildcard-was-literal
expanded
quoted-expansion
case-insensitive
## END

#### hash and newline bytes inside arms belong to the pattern
[[ 'a# b' == @(a# b|z) ]] && echo hash
[[ 'a
b' == @(a
b|z) ]] && echo newline
## STDOUT:
hash
newline
## END

#### a conditional subject requires a scalar word
[[ @(foo|bar) == x ]]
echo unreachable
## status: 1
## stdout-json: ""

#### filename expansion uses the ordinary dotglob policy
touch .one .two one two
argv.py @(one|two|.one|.two)
shopt -s dotglob
argv.py @(one|two|.one|.two)
## STDOUT:
['one', 'two']
['.one', '.two', 'one', 'two']
## END

#### parse-only mode rejects unterminated alternatives
"$SH" -n -c 'echo bad@(one|two' >/dev/null 2>&1
echo "status=$?"
## stdout: status=2

#### a nested command keeps literal hash and dollar bytes inside pattern arms
touch '#literal' x
result=$(argv.py @(#literal|x))
write -- "$result"
[[ '$.' == @($.) ]] && echo dollar
## STDOUT:
['#literal', 'x']
dollar
## END
