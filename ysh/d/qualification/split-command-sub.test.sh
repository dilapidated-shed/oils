## oils_failures_allowed: 0

#### expression and command substitutions use the same J8 Lines decoder
shopt -s ysh:all
proc produce {
  write -- '' '  plain "" text  ' ' "" ' 'j"a\u03bc"' "b'\\yff'" "u'\\u{3bc}'" "'\\U{3bc}'"
}
var values = @(produce)
assert [values === ['plain "" text', '', 'aμ', b'\yff', 'μ', 'μ']]
write --j8 -- @(produce)
## STDOUT:
"plain \"\" text"
""
"aμ"
b'\yff'
"μ"
"μ"
## END

#### preserve IFS-independent whitespace, embedded quotes, and final line
shopt -s ysh:all
IFS=x
var values = @(env printf ' \t\r\n\t left x right \r\n middle\t space \nabcj"q"')
assert [values === ['left x right', u'middle\t space', 'abcj"q"']]
echo ok
## stdout: ok

#### malformed quoted lines are structured status 4 errors in either context
shopt -s ysh:all
try { var values = @(write -- '"bad\z"') }
echo expr=$[_error.code]
try { write -- @(write -- '"good" extra') }
echo word=$[_error.code]
try { var values = @(write -- 'plain "unclosed') }
echo internal=$[_error.code]
try { write -- @(write -- '"\U03bc"') }
echo json=$[_error.code]
## STDOUT:
expr=4
word=4
internal=4
json=4
## END

#### unescaped controls and invalid UTF-8 fail, byte escapes can encode either
shopt -s ysh:all
try { var values = @(env printf '\013\n') }
echo control=$[_error.code]
try { var values = @(env printf 'text\377\n') }
echo utf8=$[_error.code]
var bytes = @(write -- "b'\\y00\\y0b\\yff'")
assert [bytes === [b'\y00\y0b\yff']]
## STDOUT:
control=4
utf8=4
## END

#### an errexit failure in the command precedes decoding its output
shopt -s ysh:all
try { var values = @(write -- '"bad\z"'; exit 23) }
echo expr=$[_error.code]
try { write -- @(write -- '"bad\z"'; exit 24) }
echo word=$[_error.code]
## STDOUT:
expr=23
word=24
## END

#### parsing a split command substitution does not run it
"$SH" -O ysh:all -n -c 'var values = @(touch executed); write -- @(touch executed)' >/dev/null &&
  test ! -e executed
