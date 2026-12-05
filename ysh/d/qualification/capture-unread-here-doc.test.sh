## our_shell: ysh

# Feed the exact source to a child shell so the source-tree highlighter
# doesn't mistake inline capture headers for unfinished here-documents.

#### an unread here-document overrides a previous input redirect

$[ENV.SH] <<'SOURCE'
var output = $(cat <<< 'would leak' <<END)
write -- "[$output]"
SOURCE

## stdout: []
## stderr-json: ""

#### an unread here-document stays empty when a split capture runs a pipeline

$[ENV.SH] <<'SOURCE'
var words = @(cat <<< 'would leak' <<-END | cat)
var length = len(words)
write -- "$length"
SOURCE

## stdout: 0
## stderr-json: ""

#### a command closure retains the unread here-document through later evaluation

$[ENV.SH] <<'SOURCE'
var emit = ^(cat <<< 'would leak' <<'END)'; write -- ran)
call io->eval(emit)
SOURCE

## stdout: ran
## stderr-json: ""

#### a procedure defined within a capture can replay an unread here-document

$[ENV.SH] <<'SOURCE'
var output = $(proc emit { cat <<< 'would leak' <<END; write -- inside; }; emit)
write -- "$output"
SOURCE

## stdout: inside
## stderr-json: ""

#### shell-word captures can close with unread here-documents

$[ENV.SH] <<'SOURCE'
write -- "quoted=$(cat <<< 'would leak' <<END)"
write -- unquoted=$(cat <<< 'would leak' <<END)
SOURCE

## STDOUT:
quoted=
unquoted=
## END
## stderr-json: ""

#### a shell-word capture can read one here-document and close before the next

$[ENV.SH] <<'SOURCE'
write -- "$(cat <<A
body
A
cat <<B)"
SOURCE

## stdout: body
## stderr-json: ""

#### a standalone here-document still requires a terminator at input EOF

$[ENV.SH] -c 'cat <<END'

## stdout-json: ""
## status: 2
