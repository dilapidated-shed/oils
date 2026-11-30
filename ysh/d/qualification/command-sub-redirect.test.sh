## oils_failures_allowed: 0

#### capture a quoted path through the private cat, removing NUL and trailing LF
printf 'alpha\000beta \n\n' > 'some file'
cat() { echo shadow; }
path='some file'
result=$(< "$path")
printf '<%s>\n' "$result"
## stdout: <alphabeta >

#### expression and command-word capture share the lone input redirect
shopt -s ysh:all
write -- '  alpha  ' '""' 'j"b\u0065ta"' > input
var scalar = $(< input)
assert [scalar === u'  alpha  \n""\nj"b\\u0065ta"']
var lines = @(< input)
assert [lines === ['alpha', '', 'beta']]
write --j8 -- @(< input)
## STDOUT:
"alpha"
""
"beta"
## END

#### only a lone file input redirection is a capture shortcut
echo data > input
printf '<%s>\n' "$(< input;)" "$(< input; :)" "$(< input
:)" "$(< input < input)" "$(<<< data)" "$(<&0)"
printf '<%s>\n' "$(
  < input
  # trailing comments are not commands
)"
## STDOUT:
<>
<>
<>
<>
<>
<>
<data>
## END

#### private cat reads stdin after the selected descriptor is installed
echo wrong > input
printf 'from stdin\n' | {
  result=$(3< input)
  printf '<%s>\n' "$result"
}
## stdout: <from stdin>

#### missing-file status propagates through assignment and strict splices
result=$(< missing)
echo assignment=$?
shopt -s ysh:all
try { var lines = @(< missing) }
echo split=$[_error.code]
## STDOUT:
assignment=1
split=1
## END
