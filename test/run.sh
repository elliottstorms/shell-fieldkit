#!/bin/bash
# run.sh - the whole test suite. No framework, no dependencies, one exit code.
#
# Every claim the READMEs make is asserted here, including the bug-shaped ones:
# a lock held by a dead process is reaped, a lock held by a live one is not, a
# watchdog leaves no orphan sleep, a tripwire fires on a planted secret, and a
# resolved failure stops being reported. If a test here is deleted, the claim it
# defends should be deleted from the docs in the same commit.

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$(pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok()   { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad()  { echo "  FAIL $1" >&2; FAIL=$((FAIL + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }

. "$ROOT/lib/lockfile.sh"
. "$ROOT/lib/watchdog.sh"
. "$ROOT/lib/tripwire.sh"
. "$ROOT/lib/preflight.sh"
. "$ROOT/lib/report.sh"

echo "== lockfile =="
L="$TMP/a.lock"
lock_acquire "$L"; check "acquires a free lock" "$?" "0"
check "records our pid" "$(lock_holder "$L")" "$$"

# A lock whose holder is alive must be refused, no matter how old it looks.
echo 1 > "$L"                       # pid 1 is always running
lock_acquire "$L"; check "refuses a lock held by a live process" "$?" "1"

# A lock whose holder is gone is a crash leftover, and must be reaped. 99999 is
# chosen to be above the default pid_max on the platforms this targets.
echo 99999 > "$L"
touch -t 200001010000 "$L"          # and old enough to clear the age check
lock_acquire "$L"; check "reaps a lock whose holder is dead" "$?" "0"

# Release only removes OUR lock, so a lock retaken by another process survives.
echo 4242 > "$L"
lock_release "$L"
check "release leaves another process's lock alone" "$([ -f "$L" ] && echo present)" "present"
echo $$ > "$L"; lock_release "$L"
check "release removes our own lock" "$([ -f "$L" ] || echo gone)" "gone"

# A live holder that is genuinely the same process must be refused. lock_acquire
# now records our start time next to our pid, so re-acquiring our own fresh lock
# hits the same-process path and is turned away.
rm -f "$L"
lock_acquire "$L"                   # writes "$$ <our start time>"
lock_acquire "$L"; check "refuses a lock held by the same live process" "$?" "1"

# The recycled-PID trap: a crashed holder's pid handed to an unrelated live
# process. Simulate it with OUR live pid but a start time that cannot be ours, so
# `kill -0` still succeeds yet the recorded identity no longer matches. The lock
# is left FRESH on purpose: a real recycle happens moments after the crash, well
# inside max_age, so aging the file here would prove only the age fallback and
# leave the start-time reap (the whole point) untested. A mismatching identity is
# positive proof the holder is gone and must be reaped on that proof alone.
rm -f "$L"
printf '%s %s\n' "$$" "Thu Jan 1 00:00:00 2000" > "$L"
lock_acquire "$L"; check "reaps a FRESH lock whose pid was recycled" "$?" "0"
check "reap records our pid" "$(lock_holder "$L")" "$$"

# And the age fallback still stands on its own for the case identity cannot speak
# to: a dead-and-not-reused PID (no live process, no start time to compare).
echo 99999 > "$L"
touch -t 200001010000 "$L"
lock_acquire "$L"; check "reaps an old lock via the age fallback" "$?" "0"

# The cold-start race: many processes starting from NO lock in the same instant
# must not all acquire. A non-atomic check-then-write lets every racer read
# "absent" before any writes, so every one takes the lock; the whole point of a
# single-instance lock is that exactly one does. Launch a burst of concurrent
# acquires on a fresh path and assert precisely one wins. (Every sequential test
# above passes under the broken version too, so this is the only one that sees
# the bug.)
RACE="$TMP/race.lock"
rm -f "$RACE"
mkdir -p "$TMP/won"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  ( lock_acquire "$RACE" && : > "$TMP/won/$i" ) &
done
wait
winners="$(find "$TMP/won" -type f 2>/dev/null | wc -l | tr -d ' ')"
check "only one of 20 concurrent cold starts acquires" "$winners" "1"
rm -rf "$TMP/won"; rm -f "$RACE"

echo "== watchdog =="
run_with_timeout 5 true;  check "passes through a success exit" "$?" "0"
run_with_timeout 5 false; check "passes through a failure exit" "$?" "1"

# Count matching processes portably. `pgrep -c` is not usable here: on Linux it
# prints "0" AND exits nonzero when nothing matches, so the usual `|| echo 0`
# fallback appends a second zero and the comparison sees "0\n0". BSD pgrep does
# not, so this passes locally on macOS and fails only in CI. Counting lines
# ourselves behaves the same everywhere.
procs() { pgrep -f "$1" 2>/dev/null | wc -l | tr -d ' '; }

# Poll up to ~3s for a process pattern to drain to an expected count, instead of
# assuming a fixed sleep is long enough. Reaping a killed process is a beat
# slower on a loaded CI runner than on a quiet laptop, and a bare `sleep 1;
# check` turns that beat into a flaky failure: the assertion is still exact (a
# process that genuinely survives never reaches the count and still fails), it
# just stops racing the scheduler. Echoes the final observed count.
wait_procs() {
  _wp_pat="$1"; _wp_want="$2"; _wp_n="$(procs "$_wp_pat")"
  for _wp_i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    [ "$_wp_n" = "$_wp_want" ] && break
    sleep 0.25
    _wp_n="$(procs "$_wp_pat")"
  done
  echo "$_wp_n"
}

before="$(procs 'sleep 9')"
run_with_timeout 1 sleep 9
check "reports 124 when the timeout fires" "$?" "124"
check "kills the timed-out command" "$(wait_procs 'sleep 9' "$before")" "$before"

# The orphan bug: after a FAST command, the watchdog's own sleep must be gone
# too, not left running for the full timeout holding stdout open.
run_with_timeout 30 true
check "leaves no orphan watchdog sleep" "$(wait_procs 'sleep 30' 0)" "0"

# The escalation: a command that ignores TERM must still be stopped, by a KILL
# after the grace period. A fifo with no writer blocks the process in-place, in
# ONE process, so there is no child to muddy the check; `trap "" TERM` makes it
# decline the polite signal. Without escalation this returns the job's own exit
# and leaves it running; with it, 124 and gone.
FIFO="$TMP/wd.fifo"
mkfifo "$FIFO"
WATCHDOG_KILL_AFTER=1 run_with_timeout 1 bash -c 'trap "" TERM; read _ < '"$FIFO"
check "reports 124 for a command that ignores SIGTERM" "$?" "124"
check "escalates to SIGKILL when TERM is ignored" "$(wait_procs "read _ < $FIFO" 0)" "0"

# The descendant bug: a job shaped like `worker & wait` must not leave the worker
# running when the timeout fires. Signalling only the direct child kills the thin
# `wait` shell and reparents the worker to init, still burning the clock the
# timeout was meant to bound. The tree snapshot has to reach it. `sleep 97` is a
# pattern unique to this test so the count cannot collide with another block's.
before97="$(procs 'sleep 97')"
WATCHDOG_KILL_AFTER=1 run_with_timeout 1 bash -c 'sleep 97 & wait'
check "reports 124 when a worker outlives the timeout" "$?" "124"
check "reaps a grandchild worker, not just the direct child" "$(wait_procs 'sleep 97' "$before97")" "$before97"

echo "== tripwire =="
mkdir -p "$TMP/tree/nested"
echo "just some ordinary config" > "$TMP/tree/clean.txt"
tripwire_scan "$TMP/tree" >/dev/null; check "passes a clean tree" "$?" "0"

printf 'aws_key = AKIA%s\n' "0123456789ABCDEF" > "$TMP/tree/nested/leak.txt"
tripwire_scan "$TMP/tree" >/dev/null 2>&1; check "fires on a planted credential" "$?" "2"
rm -f "$TMP/tree/nested/leak.txt"

# A secret in a file grep would call binary (it carries a NUL byte) must still
# fire. Skipping binaries (grep -I) turns such a file into a silent pass, which
# defeats a fail-closed scan: a key can sit in a cache, a compiled blob, or an
# image's metadata. The credential shape is split across printf args so this
# source file does not itself carry a contiguous one.
printf 'cache\000 aws_key = AKIA%s\n' "0123456789ABCDEF" > "$TMP/tree/nested/blob.bin"
tripwire_scan "$TMP/tree" >/dev/null 2>&1; check "fires on a secret in a binary file" "$?" "2"
rm -f "$TMP/tree/nested/blob.bin"

echo 'internal.example.com' > "$TMP/tree/extra.txt"
tripwire_scan "$TMP/tree" 'internal\.example\.com' >/dev/null 2>&1
check "fires on a caller-supplied pattern" "$?" "2"
rm -f "$TMP/tree/extra.txt"

# The byline exception: the literal alone is fine, the literal sharing a line
# with denied content is not.
echo 'Copyright (c) Example Author' > "$TMP/tree/LICENSE"
tripwire_allow_line "$TMP/tree" "Example Author" 'secret|internal'
check "allows a clean byline line" "$?" "0"
echo 'Example Author <internal>' > "$TMP/tree/BAD"
tripwire_allow_line "$TMP/tree" "Example Author" 'secret|internal' >/dev/null 2>&1
check "rejects a byline line carrying denied content" "$?" "2"
rm -f "$TMP/tree/BAD"

# And the same must hold in a file grep would call binary: a NUL byte must not
# turn the content re-check into a silent pass, or the exception becomes the hole
# it was written to avoid.
printf 'Example Author <internal>\000x\n' > "$TMP/tree/BADBLOB.bin"
tripwire_allow_line "$TMP/tree" "Example Author" 'secret|internal' >/dev/null 2>&1
check "rejects a denied byline line in a binary file" "$?" "2"
rm -f "$TMP/tree/BADBLOB.bin"

echo "== preflight =="
PREFLIGHT_FAILURES=0
need_cmd sh "install a shell"
preflight_done >/dev/null; check "passes when dependencies exist" "$?" "0"

PREFLIGHT_FAILURES=0
need_cmd definitely-not-a-real-binary "install the thing" 2>/dev/null
preflight_done >/dev/null 2>&1; check "fails on a missing command" "$?" "1"

PREFLIGHT_FAILURES=0
need_ok "false" "make it true" 2>/dev/null
need_cmd another-fake-binary "install it" 2>/dev/null
check "collects every failure, not just the first" "$PREFLIGHT_FAILURES" "2"

PREFLIGHT_FAILURES=0
need_writable "$TMP/newdir" "check the volume"
preflight_done >/dev/null; check "creates and verifies a writable dir" "$?" "0"

echo "== report =="
REPORT_FILE="$TMP/STATUS.md"
report_event code note "widget: started" "" no
report_ok code backup "widget: mirrored" "abc1234"
check "appends one line per event" "$(wc -l < "$REPORT_FILE" | tr -d ' ')" "2"
check "marks verified rows" "$(tail -1 "$REPORT_FILE" | awk -F'|' '{gsub(/ /,"",$6); print $6}')" "yes"

: > "$REPORT_FILE"
report_event code job-failure "drip: upload failed" "" no
check "reports an open failure" "$(report_open_failures | wc -l | tr -d ' ')" "1"

report_event code note "drip: reauthorized" "" yes
check "stops reporting a resolved failure" "$(report_open_failures | wc -l | tr -d ' ')" "0"

: > "$REPORT_FILE"
report_event code job-failure "alpha: broke" "" no
report_event code note "beta: unrelated" "" yes
check "an unrelated later event does not resolve it" "$(report_open_failures | wc -l | tr -d ' ')" "1"

: > "$REPORT_FILE"
printf '2000-01-01 09:00 | code | job-failure | ancient: broke |  | no\n' > "$REPORT_FILE"
check "ages out an old failure" "$(report_open_failures 3 | wc -l | tr -d ' ')" "0"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "ALL PASS"
