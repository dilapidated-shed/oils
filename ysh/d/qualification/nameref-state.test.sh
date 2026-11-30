#!/usr/bin/env grease

#### clearing the name-reference flag preserves the holder's other flags
target=value
typeset -nrx ref=target
echo "$ref/${ref@a}"
ref=changed
echo "$target"
typeset +n ref
echo "$ref/${ref@a}"
## STDOUT:
value/rxn
changed
target/rx
## END

#### clearing and assigning in one declaration updates the holder
target=original
typeset -n ref=target
typeset +n ref=holder
echo "$ref/$target/${ref@a}"
## STDOUT:
holder/original/
## END

#### an undefined reference holder is distinct from a typed Null value
shopt -s ysh:upgrade
set +o errexit +o nounset
typeset -n ref
var actual_null = null
echo "ref=${ref-unset} attr=${ref@a} null=$[type(actual_null)]"
( typeset -n actual_null ) 2>/dev/null
echo null-status=$?
( shopt -s strict_nameref; echo "$ref" ) 2>/dev/null
echo ref-status=$?
## STDOUT:
ref=unset attr=n null=Null
null-status=1
ref-status=1
## END

#### a bare holder can acquire a target while a defined empty holder loses its flag
typeset -n bare
typeset -n empty=
echo "${bare-unset}/${bare@a}"
echo "${empty-unset}/${empty@a}"
target=value
bare=target
empty=target
echo "$bare/${bare@a}"
echo "$empty/${empty@a}"
## STDOUT:
unset/n
/
value/n
target/
## END

#### assigning a missing target creates the target and leaves the holder intact
typeset -n ref=new_target
echo "before=${ref-missing} target=${new_target-missing}"
ref=created
echo "after=$ref target=$new_target attr=${ref@a}"
unset ref
echo "after=${ref-missing} target=${new_target-missing} attr=${ref@a}"
## STDOUT:
before=missing target=missing
after=created target=created attr=n
after=missing target=missing attr=n
## END

#### parameter defaults can assign a missing target through its reference
typeset -n ref=new_target
echo "${ref:=fallback} $new_target ${ref@a}"
## STDOUT:
fallback fallback n
## END

#### strict invalid targets fail and permissive lookup clears the flag
typeset -n ref='a[2]'
shopt -s strict_nameref
( echo "$ref" ) 2>/dev/null
echo strict-status=$?
shopt -u strict_nameref
echo "literal=$ref attr=${ref@a}"
ref=direct
echo "$ref"
## STDOUT:
strict-status=1
literal=a[2] attr=
direct
## END

#### a declaration through a local reference creates the missing target globally
initialize() {
  local -n ref=created
  local ref=value
  echo "$ref/${ref@a}"
}
initialize
echo "${ref-unset}/$created"
## STDOUT:
value/n
unset/value
## END

#### presence tests and arithmetic observe the target's value
typeset -n ref
[[ -v ref ]]
echo "bare=$?"
ref=target
[[ -v ref ]]
echo "absent=$?"
target=3
[[ -v ref ]]
echo "present=$? value=$((ref + 1))"
(( ref++ ))
echo "$target"
## STDOUT:
bare=1
absent=1
present=0 value=4
4
## END
