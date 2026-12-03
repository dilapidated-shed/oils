## our_shell: ysh

#### configured HOME stays literal while a suffix glob expands

mkdir -- 'grease home[*]' 'grease home*' 'grease home'
touch -- 'grease home[*]/entry-right' 'grease home/entry-glob'
setglobal ENV.HOME = 'grease home[*]'
var generated = '~'

write -- ~ ~/entry-right '~' \~ $generated ~$generated

proc report {
  write -- $[ENV.HOME] ~/leaf
}

HOME=prefix report

setglobal ENV.HOME = 'grease home'
write -- ~/entry-*

## STDOUT:
grease home[*]
grease home[*]/entry-right
~
~
~
~~
prefix
grease home[*]/leaf
grease home/entry-glob
## END
## stderr-json: ""

#### redirections, braces, and shell arrays use the same expansion

setglobal ENV.HOME = 'tilde home'
mkdir -- 'tilde home'
write -- redirected > ~/output
cat 'tilde home/output'

var words = :| ~/{first,second} "~/literal" |
write -- @words
write -- {~,relative}/tail

## STDOUT:
redirected
tilde home/first
tilde home/second
~/literal
tilde home/tail
relative/tail
## END
## stderr-json: ""

#### assignment prefixes and unquoted parameter words have separate rules

shopt --unset no_osh_builtins no_parse_sh_arith
setglobal ENV.HOME = '/grease-configured-home'

readonly assigned=~:~/suffix
write -- "$assigned"
write -- ordinary=~
GREASE_TILDE_PATH=~:~/tail sh -c 'printf "%s\n" "$GREASE_TILDE_PATH"'
write -- ${GREASE_TILDE_UNSET:-~} "${GREASE_TILDE_UNSET:-~}" ${GREASE_TILDE_UNSET:-"~"}
readonly nested=~:${GREASE_TILDE_UNSET-~:~}
write -- "$nested"

var root_home = $(python3 -c 'import pwd; print(pwd.getpwnam("root").pw_dir)')
slash_chain=~/~/~root
assert [getVar('slash_chain') === '/grease-configured-home//grease-configured-home/' ++ root_home]
readonly named_slash=~root/~
assert [getVar('named_slash') === root_home ++ '/~']
readonly colon_slash=~:~/~root
assert [getVar('colon_slash') === '/grease-configured-home:/grease-configured-home/' ++ root_home]
intervening=~/part/~root
extra_slash=~//~root
assert [getVar('intervening') === '/grease-configured-home/part/~root']
assert [getVar('extra_slash') === '/grease-configured-home//~root']
write -- ~/~root > ordinary-slash.txt
var ordinary_slash = $(cat ordinary-slash.txt)
assert [ordinary_slash === '/grease-configured-home/~root']
GREASE_TILDE_PATH=~/~root sh -c 'printf "%s\n" "$GREASE_TILDE_PATH"' > prefix-slash.txt
var prefix_slash = $(cat prefix-slash.txt)
assert [prefix_slash === '/grease-configured-home/' ++ root_home]
write -- slash-assignments

declare -A table=([~]=bare)
write -- "${table['~']:-missing}" "${table['/grease-configured-home']:-missing}"
case ('~') {
  ~ { write -- case-literal }
  (else) { write -- case-expanded }
}

## STDOUT:
/grease-configured-home:/grease-configured-home/suffix
ordinary=~
/grease-configured-home:/grease-configured-home/tail
/grease-configured-home
~
~
/grease-configured-home:~:~
slash-assignments
bare
missing
case-literal
## END
## stderr-json: ""

#### passwd supplies a fallback and an explicitly empty HOME expands to empty

var login = $(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_name)')
var account_home = $(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
call propView(ENV)->erase('HOME')
var unset_home = :| ~ |
assert [unset_home[0] === account_home]

setglobal ENV.HOME = 42
var non_string_home = :| ~ |
assert [non_string_home[0] === account_home]

setglobal ENV.HOME = ''
var empty_home = :| ~ |
assert [len(empty_home) === 1]
assert [empty_home[0] === '']
var named_home = $( $[ENV.SH] -c "write -- ~$login" )
assert [named_home === account_home]
write -- pass

## STDOUT:
pass
## END
## stderr-json: ""

#### unknown logins remain literal until strict_tilde is enabled

shopt --unset strict_tilde
write -- ~grease_tilde_user_not_registered_72eb4def
shopt --set strict_tilde
write -- ~grease_tilde_user_not_registered_72eb4def
write -- unreachable

## STDOUT:
~grease_tilde_user_not_registered_72eb4def
## END
## status: 1
