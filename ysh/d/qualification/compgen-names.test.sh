#### variable completion preserves frame order and repeats shadowed names
cg_z=outer
cg_a=outer
f() {
  local cg_b=local cg_z=shadow
  compgen -A variable -P '[' -S ']' cg_
}
f
## STDOUT:
[cg_z]
[cg_a]
[cg_b]
[cg_z]
## END

#### export completion deduplicates names and includes dynamically visible exports
export cg_z=outer cg_a=outer
inner() {
  local cg_c=shadow
  compgen -A export cg_
}
outer() {
  local cg_z=replacement cg_c=exported cg_hidden=local
  export cg_z cg_c
  inner
}
outer
## STDOUT:
cg_z
cg_a
cg_c
## END

#### actions retain command line order and append word-list candidates last
cg_private=variable
export cg_shared=exported
compgen -W 'cg_extra cg_shared' -A export +v -e -- cg_ ignored
## STDOUT:
cg_shared
cg_private
cg_shared
cg_shared
cg_extra
cg_shared
## END

#### invalid word-list syntax prevents earlier actions from producing output
cg_first=variable
compgen -v -W '${' cg_
echo status=$?
## stdout: status=2

#### export completion sees string ENV properties with the current environment options
export cg_z=exported cg_a=exported
shopt --set ysh:upgrade
setglobal ENV.cg_z = 'replacement'
setglobal ENV.cg_extra = ''
setglobal ENV.cg_non_string = 42
compgen -e cg_
echo after-no-exported:
shopt --set no_exported
compgen -A export cg_
## STDOUT:
cg_z
cg_a
cg_extra
after-no-exported:
cg_z
cg_extra
## END

#### an ordinary local ENV variable does not interfere with OSH export completion
export cg_visible=outer
f() {
  local ENV=value
  compgen -e cg_
}
f
## stdout: cg_visible
