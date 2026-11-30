## our_shell: ysh

#### the home rc file runs before sorted non-hidden fragments
var config = "$[ENV.TMP]/home/.config/oils"
mkdir -p "$config/yshrc.d" "$[ENV.TMP]/xdg/oils"
write -- r'''
test "$_this_dir" = "$[ENV.TMP]/home/.config/oils"
var trace = 'base'
write -- "base:$0:$1:$-"
shift
''' > "$config/yshrc"
write -- 'setvar trace = "$trace:last"' > "$config/yshrc.d/90-last"
write -- r'''
test "$_this_dir" = "$[ENV.TMP]/home/.config/oils/yshrc.d"
setvar trace = "$trace:first:$1"
''' > "$config/yshrc.d/10 first"
write -- 'write -- skipped-hidden' > "$config/yshrc.d/.hidden"
write -- 'write -- skipped-xdg' > "$[ENV.TMP]/xdg/oils/yshrc"
env "HOME=$[ENV.TMP]/home" "XDG_CONFIG_HOME=$[ENV.TMP]/xdg" $[ENV.SH] -ic 'write -- "$trace:$0:${_this_dir-unset}"' main-label start end
## STDOUT:
base:main-label:start:ieu
base:first:end:last:main-label:unset
## END
## stderr-json: ""

#### an explicit rcfile still uses the default fragment directory
var config = "$[ENV.TMP]/home/.config/oils"
mkdir -p "$config/yshrc.d"
write -- 'write -- skipped-default' > "$config/yshrc"
write -- 'write -- default-fragment' > "$config/yshrc.d/01"
write -- 'write -- explicit-rcfile' > 'explicit file'
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcfile 'explicit file' -ic 'write -- main'
## STDOUT:
explicit-rcfile
default-fragment
main
## END
## stderr-json: ""

#### an explicit rcdir still uses the default rcfile
var config = "$[ENV.TMP]/home/.config/oils"
mkdir -p "$config/yshrc.d" 'explicit dir'
write -- 'write -- default-rcfile' > "$config/yshrc"
write -- 'write -- skipped-default-fragment' > "$config/yshrc.d/01"
write -- 'write -- explicit-fragment' > 'explicit dir/01'
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir 'explicit dir' -ic 'write -- main'
## STDOUT:
default-rcfile
explicit-fragment
main
## END
## stderr-json: ""

#### repeated rcdir flags select the last directory
mkdir -p first last
write -- 'write -- skipped-first' > first/01
write -- 'write -- last-fragment' > last/01
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir first --rcdir last -ic 'write -- main'
## STDOUT:
last-fragment
main
## END
## stderr-json: ""

#### norc suppresses both default and explicit startup paths
var config = "$[ENV.TMP]/home/.config/oils"
mkdir -p "$config/yshrc.d" explicit
write -- 'write -- skipped-default' > "$config/yshrc"
write -- 'write -- skipped-default-fragment' > "$config/yshrc.d/01"
write -- 'write -- skipped-explicit' > explicit/rcfile
write -- 'write -- ran-eval' > eval.ysh
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --norc -ic 'write -- skipped-default-startup'
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir explicit --rcfile explicit/rcfile --eval eval.ysh --norc -ic 'write -- skipped-explicit-startup'
## STDOUT:
skipped-default-startup
ran-eval
skipped-explicit-startup
## END
## STDERR:
ysh warning: --rcfile ignored with --norc
ysh warning: --rcdir ignored with --norc
## END

#### noninteractive commands ignore the rcdir and rcfile flags
mkdir -p explicit
write -- 'write -- skipped-explicit' > explicit/rcfile
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir explicit --rcfile explicit/rcfile --norc -c 'write -- batch'
## stdout: batch
## STDERR:
ysh warning: --rcfile ignored in non-interactive shell
ysh warning: --rcdir ignored in non-interactive shell
## END

#### a missing rcdir is silently ignored
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir absent/dir -ic 'write -- main'
## stdout: main
## stderr-json: ""

#### startup reads HOME before eval and resolves a relative home after eval changes cwd
var config = "$[ENV.TMP]/after-cd/home/.config/oils"
var alternate = "$[ENV.TMP]/alternate/.config/oils"
mkdir -p "$config/yshrc.d" "$alternate/yshrc.d"
write -- 'setglobal ENV.HOME = "$[ENV.TMP]/alternate"' 'cd "$[ENV.TMP]/after-cd"' > eval.ysh
write -- 'write -- original-home' > "$config/yshrc"
write -- 'write -- original-fragment' > "$config/yshrc.d/01"
write -- 'write -- skipped-alternate' > "$alternate/yshrc"
write -- 'write -- skipped-alternate-fragment' > "$alternate/yshrc.d/01"
env HOME=home $[ENV.SH] --eval eval.ysh -ic 'test "$[ENV.HOME]" = "$[ENV.TMP]/alternate"'
## STDOUT:
original-home
original-fragment
## END
## stderr-json: ""

#### fragment discovery happens before sourcing the rc file
var config = "$[ENV.TMP]/home/.config/oils"
mkdir -p "$config/yshrc.d"
write -- r'''
write -- 'write -- skipped-created' > "$_this_dir/yshrc.d/02-created"
rm -- "$_this_dir/yshrc.d/03-removed"
''' > "$config/yshrc"
write -- 'write -- kept' > "$config/yshrc.d/01-kept"
write -- 'write -- skipped-removed' > "$config/yshrc.d/03-removed"
env "HOME=$[ENV.TMP]/home" $[ENV.SH] -ic 'write -- main'
## STDOUT:
kept
main
## END
## stderr-json: ""

#### a return from one fragment leaves its status for the next
mkdir -p fragments
write -- 'return 7' 'write -- skipped-tail' > fragments/01
write -- 'write -- "next:$?"' > fragments/02
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir fragments -ic 'write -- main'
## STDOUT:
next:7
main
## END
## stderr-json: ""

#### the rcdir flag requires a directory operand
$[ENV.SH] --rcdir
## status: 2
## stdout-json: ""

#### an attached rcdir argument is rejected during flag parsing
$[ENV.SH] --rcdir=fragments -ic 'write -- skipped-main'
## status: 2
## stdout-json: ""

#### empty HOME and rcdir values keep discovery relative to cwd
mkdir -p '.config/oils/yshrc.d' empty-override
write -- 'write -- cwd-default' > '.config/oils/yshrc'
write -- 'write -- cwd-default-fragment' > '.config/oils/yshrc.d/01'
env 'HOME=' $[ENV.SH] -ic 'write -- first-main'
cd empty-override
write -- 'write -- cwd-fragment' > 01
env 'HOME=' $[ENV.SH] --rcfile /dev/null --rcdir '' -ic 'write -- second-main'
## STDOUT:
cwd-default
cwd-default-fragment
first-main
cwd-fragment
second-main
## END
## stderr-json: ""

#### fragment paths stay relative when the rcfile changes cwd
mkdir -p fragments next/fragments
write -- 'cd next' > rcfile
write -- 'write -- skipped-old-cwd' > fragments/01
write -- 'write -- new-cwd' > next/fragments/01
write -- 'write -- skipped-unlisted' > next/fragments/02
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcfile rcfile --rcdir fragments -ic 'write -- main'
## STDOUT:
new-cwd
main
## END
## stderr-json: ""

#### a directory among the matched fragments ends startup
mkdir -p fragments/02-directory
write -- 'write -- ran-first-fragment' > fragments/01
write -- 'write -- skipped-last-fragment' > fragments/03
env "HOME=$[ENV.TMP]/home" $[ENV.SH] --rcdir fragments -ic 'write -- skipped-main'
## status: 2
## stdout: ran-first-fragment
