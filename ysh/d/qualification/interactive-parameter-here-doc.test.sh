## our_shell: ysh

#### nested defaults and replacement patterns reject before reading a body

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
var output = $(write -- ${missing_outer:-${missing_inner:+$(cat <<END
write -- resumed-default
var output = $(write -- ${missing_outer/pattern/$(cat <<END
write -- resumed-replacement
exit
INPUT
grep -Fc "Here docs aren't allowed in expressions" diagnostic

## STDOUT:
resumed-default
resumed-replacement
2
## END
## stderr-json: ""

#### quoted defaults recover at the header inside a multiline typed argument

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
json write ("${missing_outer:-
$(cat <<END
write -- resumed-typed
var output = $(write -- "${missing_outer:-${missing_inner:+$(cat <<END
write -- resumed-nested
exit
INPUT
grep -Fc "Here docs aren't allowed in expressions" diagnostic

## STDOUT:
resumed-typed
resumed-nested
2
## END
## stderr-json: ""

#### escaped capture text and ordinary parameter captures read the right lines

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
var literal = $(write -- "${missing_outer:-\$(cat <<END
}")
write -- "$literal"
write -- ${missing_outer:-$(cat <<END
ordinary
END
)}
write -- done
exit
INPUT
if grep -Fq "Here docs aren't allowed in expressions" diagnostic {
  exit 1
}

## stdout-json: "$(cat <<END\nordinary\ndone\n"
## stderr-json: ""
