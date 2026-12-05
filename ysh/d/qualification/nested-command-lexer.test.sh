## our_shell: ysh

#### a command substitution in a captured var declaration preserves literal words

var outer = $(var inner = $(write -- 0bzz 0b00101 0x00f relative/leaf); write -- "$inner")
write -- "$outer"

## STDOUT:
0bzz
0b00101
0x00f
relative/leaf
## END
## stderr-json: ""

#### nested command fragments and split captures honor quotes and comments

var outer = $(
  var command = ^(
    var parts = @(
      write -- 0o89 'close)literal' # ) stays in the comment
    )
    write -- @parts
  )
  call io->eval(command)
)
write -- "$outer"

## STDOUT:
0o89
close)literal
## END
## stderr-json: ""

#### typed expressions inside nested substitutions recognize division and Eggex

var outer = $(
  var inner = $(
    var quotient = 0b1000 / 2
    var pattern = / %start ( '/tmp/item' ')' ) %end /
    if ('/tmp/item)' ~ pattern) {
      write -- $[str(quotient)]
    }
  )
  write -- "$inner"
)
write -- "$outer"

## STDOUT:
4.0
## END
## stderr-json: ""

#### a malformed base-prefixed literal in a captured typed expression fails to parse

var outer = $(
  var malformed = 0b102
  write -- unreachable
)
write -- "$outer"

## stdout-json: ""
## status: 2
