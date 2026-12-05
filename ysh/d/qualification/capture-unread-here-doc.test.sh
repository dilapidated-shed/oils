## our_shell: ysh

#### an unread here-document overrides a previous input redirect

var output = $(cat <<< 'would leak' <<END)
write -- "[$output]"

## stdout: []
## stderr-json: ""

#### an unread here-document stays empty when a split capture runs a pipeline

var words = @(cat <<< 'would leak' <<-END | cat)
var length = len(words)
write -- "$length"

## stdout: 0
## stderr-json: ""

#### a command closure retains the unread here-document through later evaluation

var emit = ^(cat <<< 'would leak' <<'END)'; write -- ran)
call io->eval(emit)

## stdout: ran
## stderr-json: ""

#### a procedure defined within a capture can replay an unread here-document

var output = $(proc emit { cat <<< 'would leak' <<END; write -- inside; }; emit)
write -- "$output"

## stdout: inside
## stderr-json: ""

#### shell-word captures can close with unread here-documents

write -- "quoted=$(cat <<< 'would leak' <<END)"
write -- unquoted=$(cat <<< 'would leak' <<END)

## STDOUT:
quoted=
unquoted=
## END
## stderr-json: ""

#### a shell-word capture can read one here-document and close before the next

write -- "$(cat <<A
body
A
cat <<B)"

## stdout: body
## stderr-json: ""

#### a standalone here-document still requires a terminator at input EOF

$[ENV.SH] -c 'cat <<END'

## stdout-json: ""
## status: 2
