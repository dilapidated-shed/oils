## our_shell: ysh

#### declarations in conditional blocks preserve captured shell words

if (true) {
  var text = $(write -- 0bzz relative/leaf)
  var parts = [$(write -- 'close}literal'), $(write -- 0oxx)]
  write -- "$text" @parts
}

## STDOUT:
0bzz
relative/leaf
close}literal
0oxx
## END
## stderr-json: ""

#### split captures work inside a captured procedure and loop body

var captured = $(
  proc emit {
    for value in 0o89 {
      var parts = @(write -- "$value" 0xyy 'close)literal')
      write -- @parts
    }
  }
  emit
)
write -- "$captured"

## STDOUT:
0o89
0xyy
close)literal
## END
## stderr-json: ""

#### a brace group supports command closures and integer XOR

{
  var action = ^(write -- 0xyy)
  call io->eval(action)
  var answer = 1 ^ (2)
  write -- $[str(answer)]
}

## STDOUT:
0xyy
3
## END
## stderr-json: ""

#### malformed base-prefixed literals in a block expression still fail

if (true) {
  var valid = $(write -- 0bzz)
  var invalid = 0bzz
  write -- unreachable
}

## status: 2
