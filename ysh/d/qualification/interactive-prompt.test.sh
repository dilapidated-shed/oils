## our_shell: ysh

#### renderPrompt returns literal text and a non-function falls back to PS1

setglobal ENV.PS1 = 'fallback> '

cat > literal.rc <<'EOF'
func renderPrompt(io) {
  return (r'RAW \w $HOME > ')
}
EOF

cat > fallback.rc <<'EOF'
var renderPrompt = 'not a function'
EOF

write -- 'write -- literal' | $[ENV.SH] -i --rcfile literal.rc
write -- 'write -- fallback' | $[ENV.SH] -i --rcfile fallback.rc

## STDOUT:
literal
^D
fallback
^D
## END
## stderr-json: "RAW \\w $HOME > RAW \\w $HOME > ysh fallback> ysh fallback> "

#### renderPrompt uses expression errexit even after the caller disables it

cat > strict.rc <<'EOF'
func renderPrompt(io) {
  false
  return ('unreachable')
}
EOF

write -- 'shopt --unset errexit' 'write -- alive' | $[ENV.SH] -i --rcfile strict.rc

## STDOUT:
alive
^D
## END
## stderr-json: "<Runtime error: Command failed with status 1><Runtime error: Command failed with status 1><Runtime error: Command failed with status 1>"

#### renderPrompt inherits the prior status and isolates error and pipeline registers

cat > registers.rc <<'EOF'
func renderPrompt(io) {
  var prompt = "prev=$? pipe=$[len(_pipeline_status)] err=$[len(_error)]"
  try { error 'inner' (code=42) }
  return (prompt ++ ' > ')
}
EOF

cat <<'EOF' | $[ENV.SH] -i --rcfile registers.rc
shopt --unset errexit
try { error 'outer' (code=23) }
false | true
write -- "outside=$? pipe=$[len(_pipeline_status)] err=$[_error.code]"
EOF

## STDOUT:
outside=1 pipe=2 err=23
^D
## END
## stderr-json: "prev=0 pipe=0 err=0 > prev=0 pipe=0 err=0 > prev=0 pipe=0 err=0 > prev=1 pipe=0 err=0 > prev=0 pipe=0 err=0 > "

#### an explicit exit 130 in renderPrompt exits the shell

cat > exit.rc <<'EOF'
func renderPrompt(io) {
  exit 130
}
EOF

shopt --unset errexit
write -- 'write -- unreachable' | $[ENV.SH] -i --rcfile exit.rc

## status: 130
## stdout-json: ""
## stderr-json: ""
