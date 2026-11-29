# Run a trap test while the shell being tested is waiting for an external command.

wait_for_path() {
  local attempts=0
  while ! test -f "$1"; do
    if test "$attempts" -eq 200; then
      echo "timed out waiting for $1" >&2
      return 1
    fi
    attempts=$((attempts + 1))
    sleep 0.01
  done
}

case $1 in
  wait)
    : > "$2/ready" || exit 1
    wait_for_path "$2/release"
    exit
    ;;
  usr1)
    signal=USR1
    setup='trap "echo usr1" USR1'
    ;;
  int)
    signal=INT
    setup='trap "echo int" INT'
    ;;
  *)
    exit 2
    ;;
esac

rendezvous=$(mktemp -d) || exit 1
trap 'rm -rf "$rendezvous"' EXIT

# The external command signals that the trap is installed and waits for the
# parent to send the signal. Keep the shell alive through that signal even
# when it ignores INT, as Bash and dash do for these background jobs.
"$SH" -c "$setup"'
  sh "$1" wait "$2"
  status=$?
  exit "$status"
' trap-test "$0" "$rendezvous" &
child=$!

if ! wait_for_path "$rendezvous/ready"; then
  kill -TERM "$child" 2>/dev/null || :
  wait "$child" 2>/dev/null || :
  exit 1
fi
kill -s "$signal" "$child"
signal_status=$?
: > "$rendezvous/release"
wait "$child"
child_status=$?
test "$signal_status" -eq 0 || exit 1
echo "status=$child_status"
