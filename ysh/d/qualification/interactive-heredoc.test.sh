## our_shell: ysh

#### a malformed header with no matching delimiter leaves later commands unread
$[ENV.SH] --norc -ic r'''
write -- before
cat <<ABSENT; )
write -- "first:$?:$LINENO"
write -- "next:$?:$LINENO"
''' 2>diagnostic
test -s diagnostic
! grep -Fq terminator diagnostic
## STDOUT:
before
first:2:3
next:0:4
## END

#### an incomplete expression takes precedence over a missing here-document delimiter
$[ENV.SH] --norc -ic r'''
cat <<ABSENT; var answer =
write -- "next:$?:$LINENO"
'''
## stdout: next:2:2

#### recovery from a malformed nested header resumes inside the abandoned block
$[ENV.SH] --norc -ic r'''
if (true) {
  cat <<ABSENT; )
  write -- "inside:$?:$LINENO"
}
write -- "after:$?:$LINENO"
'''
## STDOUT:
inside:2:3
after:2:5
## END

#### a malformed list discards all of its pending here documents
$[ENV.SH] --norc -ic r'''
cat <<true; cat <<ABSENT; )
write -- "first:$?:$LINENO"
true
write -- "next:$?:$LINENO"
'''
## STDOUT:
first:2:2
next:0:4
## END

#### a valid list missing its second delimiter executes neither document
$[ENV.SH] --norc -ic r'''
trap --add EXIT { write -- "exit:$?" }
write -- before
cat <<FIRST; cat <<ABSENT
first document must stay unread
FIRST
write -- skipped
'''
## status: 2
## STDOUT:
before
exit:2
## END

#### malformed-looking text in an unterminated document remains body data
$[ENV.SH] --norc -ic r'''
write -- before
if (true) {
  cat <<ABSENT
)
  write -- skipped
}
write -- also-skipped
'''
## status: 2
## stdout: before

#### multiple valid documents preserve order, quoting, and source line numbers
$[ENV.SH] --norc -ic r'''
var value = 'expanded'
cat <<-FIRST; cat <<'SECOND'
	$value
	FIRST
$value
SECOND
write -- "next:$?:$LINENO"
'''
## STDOUT:
expanded
$value
next:0:7
## END

#### nested here-document text cannot close a command block
$[ENV.SH] --norc -ic r'''
if (true) {
  cat <<'BODY'
}
)
BODY
  write -- "inside:$?:$LINENO"
}
write -- "after:$?:$LINENO"
'''
## STDOUT:
}
)
inside:0:6
after:0:8
## END

#### a valid document on the next line starts a fresh queue
$[ENV.SH] --norc -ic r'''
cat <<ABSENT; )
write -- "recovered:$?:$LINENO"
cat <<NEXT
keep this document
NEXT
write -- "after:$?:$LINENO"
'''
## STDOUT:
recovered:2:2
keep this document
after:0:6
## END

#### a rejected expression leaves even a matching here-document body unread
$[ENV.SH] --norc -ic r'''
cat <<true; var answer =
write -- "unread:$?:$LINENO"
true
write -- "next:$?:$LINENO"
'''
## STDOUT:
unread:2:2
next:0:4
## END

#### a pipeline continuation reaches the missing delimiter before another stage
$[ENV.SH] --norc -ic r'''
cat <<ABSENT |
)
write -- skipped
'''
## status: 2
## stdout-json: ""

#### a read body with invalid expansion stays consumed on recovery
$[ENV.SH] --norc -ic r'''
cat <<END
write -- '$('
END
write -- "next:$?:$LINENO"
'''
## stdout: next:2:4

#### a failed body expansion stops before reading a second document
$[ENV.SH] --norc -ic r'''
cat <<FIRST <<ABSENT
write -- '$('
FIRST
write -- "next:$?:$LINENO"
'''
## stdout: next:2:4
