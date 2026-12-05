## our_shell: ysh

#### eager arguments reject the header and return to the primary prompt

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
write -- ($(cat <<END
write -- resumed-capture
write -- (["$(cat <<END
write -- resumed-quote
exit
INPUT
grep -Fc "Here docs aren't allowed in expressions" diagnostic

## STDOUT:
resumed-capture
resumed-quote
2
## END
## stderr-json: ""

#### lazy arguments and quoted conditions reject an incomplete capture

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
write -- [$(cat <<END
write -- resumed-lazy
write -- ["$(cat <<END
write -- resumed-lazy-quote
if ("$(cat <<END
write -- resumed-condition
exit
INPUT
grep -Fc "Here docs aren't allowed in expressions" diagnostic

## STDOUT:
resumed-lazy
resumed-lazy-quote
resumed-condition
3
## END
## stderr-json: ""

#### typed captures and shell here-document reads still complete interactively

$[ENV.SH] -i --norc 2>diagnostic <<'INPUT'
json write ("$(write -- quoted)")
write -- $(cat <<END
ordinary
END
)
write -- done
exit
INPUT
if grep -Fq "Here docs aren't allowed in expressions" diagnostic {
  exit 1
}

## STDOUT:
"quoted"
ordinary
done
## END
## stderr-json: ""
