## our_shell: ysh

#### propView(ENV) shares the base object's own properties

var original = ENV
var properties = propView(original)
assert [type(ENV) === 'Obj']
assert [prototype(ENV) is null]
setglobal ENV.GREASE_ENV_VIEW = 'base'
write -- $[properties.GREASE_ENV_VIEW]
setvar properties.GREASE_ENV_VIEW = 'from-view'
write -- $[ENV.GREASE_ENV_VIEW]
call properties->erase('GREASE_ENV_VIEW')
write -- $[get(ENV, 'GREASE_ENV_VIEW', 'absent')]
assert [ENV is original]

## STDOUT:
base
from-view
absent
## END
## stderr-json: ""

#### nested ENV bindings expose each layer and restore the original object

setglobal ENV.GREASE_ENV_KEY = 'base'
var base = ENV

proc innermost {
  var localProperties = propView(ENV)
  assert [prototype(prototype(ENV)) is base]
  write -- "own=$[get(ENV, 'GREASE_ENV_KEY')]"
  call localProperties->erase('GREASE_ENV_KEY')
  write -- "property=$[get(ENV, 'GREASE_ENV_KEY', 'absent')] lookup=$[ENV.GREASE_ENV_KEY]"
  write -- "shell-word=${GREASE_ENV_SCOPE-unset} env=$[ENV.GREASE_ENV_SCOPE]"
  setglobal ENV.GREASE_ENV_MARK = 'child'
  setglobal ENV = null
  assert [ENV is null]
  sh -c 'printf "child=%s\\n" "$GREASE_ENV_MARK"'
}

proc outermost {
  var outer = ENV
  GREASE_ENV_KEY=inner GREASE_ENV_SCOPE=typed innermost
  assert [ENV is outer]
  write -- "outer=$[ENV.GREASE_ENV_KEY] mark=$[get(ENV, 'GREASE_ENV_MARK', 'absent')]"
}

GREASE_ENV_KEY=outer outermost
assert [ENV is base]
write -- "base=$[ENV.GREASE_ENV_KEY] mark=$[get(ENV, 'GREASE_ENV_MARK', 'absent')]"

## STDOUT:
own=inner
property=absent lookup=outer
shell-word=unset env=typed
child=child
outer=outer mark=absent
base=base mark=absent
## END
## stderr-json: ""

#### child export ignores non-strings at each layer and honors later strings

shopt --unset no_exported no_osh_builtins
export GREASE_ENV_EXPORT=exported
setglobal ENV.GREASE_ENV_EXPORT = null
setglobal ENV.GREASE_ENV_SHADOW = 'base'

proc report {
  var properties = propView(ENV)
  setvar properties.GREASE_ENV_SHADOW = 42
  write -- "lookup=$[ENV.GREASE_ENV_SHADOW]"
  sh -c 'printf "export=%s shadow=%s string=%s\\n" "$GREASE_ENV_EXPORT" "$GREASE_ENV_SHADOW" "$GREASE_ENV_STRING"'
}

GREASE_ENV_SHADOW=temporary GREASE_ENV_STRING=top report

## STDOUT:
lookup=42
export=exported shadow=base string=top
## END
## stderr-json: ""

#### prompt configuration reads base HOME while ENV exposes temporary HOME

cd /tmp
setglobal ENV.HOME = '/tmp'

proc locate {
  write -- "env=$[ENV.HOME] prompt=$[io.promptVal('w')]"
}

HOME=/var locate

## STDOUT:
env=/var prompt=~
## END
## stderr-json: ""
