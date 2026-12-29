# Parse the pinned verbose spec harness logs. Run in the evidence directory.
# gawk -v rev=... -f proofs/observe.awk proofs/expected-status.tsv active-shared-failures.tsv active/*.log
BEGIN {
    OFS = "\t"
    print "fixture", "case", "mode", "native", "reference", "stdout", "category", "replay_revision"
}
FILENAME == ARGV[1] {
    expected[$1,$2,$4] = $5
    next
}
FILENAME == ARGV[2] {
    if (FNR > 1) {
        row = $1 SUBSEP $2
        order[++row_count] = row
        mode[row] = $3
        comparison[row] = $4
        native[row] = $5
        reference[row] = $6
        category[row] = $7
    }
    next
}
FNR == 1 {
    fixture = FILENAME
    sub(/^.*\//, "", fixture)
    sub(/[.]log$/, ".test.sh", fixture)
    fixture = "spec/" fixture
    capturing = 0
}
capturing {
    if ($0 == shell " stderr:") {
        capturing = 0
        seen[stream]++
    } else {
        output[stream] = output[stream] $0 "\n"
    }
    next
}
/^case: [0-9]+$/ { number = $2; next }
/^(native-osh|osh|ysh-d|ysh) stdout:$/ {
    shell = $1
    stream = fixture SUBSEP number SUBSEP shell
    capturing = 1
    next
}
/^\[(native-osh|osh|ysh-d|ysh) (stdout|status)\]$/ {
    shell = substr($1, 2)
    field = $2
    stream = fixture SUBSEP number SUBSEP shell
    if (getline <= 0 || $1 != "Expected" || getline <= 0 || $1 != "Got") {
        print "unrecognized assertion", stream > "/dev/stderr"
        bad = 1
    } else if (field == "status]") {
        measured[stream] = $2
    } else if ($2 == "''") {
        empty[stream] = 1
    }
    next
}
function observed_status(stream) {
    if (stream in measured) return measured[stream]
    if (stream in expected) return expected[stream]
    print "status missing", stream > "/dev/stderr"
    bad = 1
    return "missing"
}
function compare_streams(row,    pair, left, right, d_status, py_status, different) {
    split(row, pair, SUBSEP)
    left = row SUBSEP (mode[row] == "osh" ? "native-osh" : "ysh-d")
    right = row SUBSEP mode[row]
    # Empty captures can be absent from verbose stdout but explicit in both assertion reports.
    if (empty[left] && empty[right]) {
        output[left] = output[right] = ""
        seen[left] = seen[right] = 1
    }
    d_status = observed_status(left)
    py_status = observed_status(right)
    different = (output[left] != output[right])
    if (seen[left] != 1 || seen[right] != 1 ||
        d_status != native[row] || py_status != reference[row] ||
        (comparison[row] != "volatile_stdout" && (comparison[row] ~ /^different_stdout/) != different)) {
        print "review observation", pair[1], pair[2], d_status, py_status > "/dev/stderr"
        bad = 1
    }
    print pair[1], pair[2], mode[row], d_status, py_status, (different ? "different" : "same"), category[row], rev
}
END {
    for (index_number = 1; index_number <= row_count; index_number++) compare_streams(order[index_number])
    exit (bad || row_count != 63 || !length(rev))
}
