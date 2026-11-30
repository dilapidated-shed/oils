#!/usr/bin/env grease

#### name reference reads and writes its target
target=old
declare -n ref=target
echo "$ref"
ref=new
echo "$target"
## STDOUT:
old
new
## END

#### nested name references resolve to one target
target=start
declare -n second=target
declare -n first=second
first=done
echo "$target/$second/$first"
## STDOUT:
done/done/done
## END

#### name reference targets use dynamic function scope
target=outer
change() {
  local target=inner
  local -n ref=target
  ref=changed
  echo "inside=$target"
}
change
echo "outside=$target"
## STDOUT:
inside=changed
outside=outer
## END

#### name reference attributes identify the holder
target=value
declare -n ref=target
echo "${ref@a}"
## STDOUT:
n
## END

#### readonly target rejects assignment through a name reference
target=value
declare -n ref=target
readonly target
ref=bad
echo unreachable
## status: 1
## STDOUT:
## END

#### circular name reference is fatal at resolution
typeset -n first=second
typeset -n second=first
echo "$first"
## status: 1
## STDOUT:
## END

#### name reference flag can be applied to an existing binding
target=value
ref=target
declare -n ref
echo "$ref/${ref@a}"
## STDOUT:
value/n
## END

#### unset through a name reference removes its target
target=value
declare -n ref=target
unset ref
echo "target=${target-unset} ref=${ref-unset} attr=${ref@a}"
## STDOUT:
target=unset ref=unset attr=n
## END
