## our_shell: ysh

#### noclobber rejects ordinary output without running the command or clearing the option
write -- original > target
shopt --set noclobber
if write -- lost > target {
  write -- overwritten
} else {
  write -- protected
}
if write -- lost-again > target {
  write -- overwritten
} else {
  write -- still-protected
}
cat target
## STDOUT:
protected
still-protected
original
## END

#### new output is created and force and append keep their separate meanings
shopt --set noclobber
write -- original > target
write -- appended >> target
cat target
write -- forced >| target
cat target
shopt --unset noclobber
write -- option-disabled > target
cat target
## STDOUT:
original
appended
forced
option-disabled
## END

#### noclobber rejects symlinks to ordinary files as well as dangling symlinks
write -- original > target
ln -s target link
ln -s missing dangling
shopt --set noclobber
if write -- lost > link {
  write -- overwritten
} else {
  write -- protected
}
if write -- unexpected > dangling {
  write -- created
} else {
  write -- dangling-protected
}
test ! -e missing
test -L link
test -L dangling
cat target
## STDOUT:
protected
dangling-protected
original
## END

#### noclobber permits devices and symlinks to them
ln -s /dev/null device
shopt --set noclobber
write -- discarded > /dev/null
write -- discarded > device
write -- alive
## stdout: alive
## stderr-json: ""

#### noclobber permits writing to a FIFO
mkfifo pipe
shopt --set noclobber
fork {
  cat pipe
}
write -- delivered > pipe
wait --all
## stdout: delivered
## stderr-json: ""
