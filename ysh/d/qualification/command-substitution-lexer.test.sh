## our_shell: ysh

#### a tilde path retains its word and assignment rules inside command substitution

setglobal ENV.HOME = '/grease-configured-home'
var root_home = $(python3 -c 'import pwd; print(pwd.getpwnam("root").pw_dir)')
var ordinary = $(write -- ~/~root)
assert [ordinary === '/grease-configured-home/~root']
var prefix = $(GREASE_TILDE_PATH=~/~root sh -c 'printf "%s\n" "$GREASE_TILDE_PATH"')
assert [prefix === '/grease-configured-home/' ++ root_home]
write -- "$ordinary" prefix-ok

## STDOUT:
/grease-configured-home/~root
prefix-ok
## END
## stderr-json: ""

#### absolute and relative paths keep their slash bytes

var paths = $(write -- /absolute/path relative/leaf //double/slash)
write -- "$paths"
write -- "$(write -- /single)" $(write -- local/leaf)
var literal = $(write -- 0bzz)
write -- "$literal"
var empty = $(< /dev/null)
assert [empty === '']

## STDOUT:
/absolute/path
relative/leaf
//double/slash
/single
local/leaf
0bzz
## END
## stderr-json: ""

#### nested command substitutions keep their own closing delimiters

var paths = $(write -- "$(write -- /inner/path 'close)literal' ./relative/tree)")
write -- "$paths"
var items = [$(write -- /a), $(write -- /b)]# expression comment
write -- $[len(items)]

## STDOUT:
/inner/path
close)literal
./relative/tree
2
## END
## stderr-json: ""

#### a typed expression inside the captured command can still contain Eggex

var captured = $(
  var pat = / %start ( '/tmp/test' ')' ) %end /
  if ('/tmp/test)' ~ pat) {
    write -- /matched/path
  }
)
write -- "$captured"
var command = ^(write -- /closed/path)
call io->eval(command)
write -- $[str(int($(write -- 8)) / 2)]

## STDOUT:
/matched/path
/closed/path
4.0
## END
## stderr-json: ""

#### split command substitution uses the same command word rules

setglobal ENV.HOME = '/grease-configured-home'
var paths = @(write -- ~/leaf /split/absolute split/relative)
write -- @paths

## STDOUT:
/grease-configured-home/leaf
/split/absolute
split/relative
## END
## stderr-json: ""
