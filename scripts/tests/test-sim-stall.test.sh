#!/usr/bin/env bash
# script-tests: serial, because it times runs against a 4 s stall window.
set -uo pipefail

# shellcheck source=scripts/tests/test-sim-harness.sh
. "$(dirname "${BASH_SOURCE[0]}")/test-sim-harness.sh"

export WORKOUT_TEST_STALL_SECONDS=4 WORKOUT_TEST_IDLE_POLL_SECONDS=1 HOME=$root/home
export STUB_LOG=$root/xcodebuild.log STUB_OUT=$root/out STUB_SEEN=$root/seen STUB_RC=0
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:\n%s\n    want:\n%s\n    stderr:\n%s\n' "$2" "$3" "$(cat "$root/err")"; fi; }
run() {
    local began=$SECONDS
    rm -f "$root/seen" "$root/load-read" "$root/shutdowns"
    env "$@" PATH="$root/bin:$PATH" "$repo/scripts/test-sim.sh" --no-build --sim "$sim" unit >"$root/out" 2>"$root/err"
    status=$?
    took=$((SECONDS - began))
}
err() { sed 's/; log: .*//' "$root/err"; }
last() { tail -1 "$root/out" | sed 's/.* exit=\([0-9]*\) .*/exit=\1/'; }
shutdowns() { cat "$root/shutdowns" 2>/dev/null; }
stopped="stopped xcodebuild test-without-building: no test started or finished for 4 s (WORKOUT_TEST_STALL_SECONDS)"

printf '%s\n' "◇ Test run started." "◇ Test logsASet() started." "◇ Test pressHangs() started." \
    "✔ Test logsASet() passed after 0.100 seconds." >"$root/xcodebuild.log"
run STUB_SPIN=120 STUB_TESTS="Test crashed with signal term"
expect "a run spinning in a test it never finishes is stopped, names that test alone, and exits 79" \
    "$status $(err) | $(last) $([ "$took" -lt 120 ] && echo before-it-exited-itself)" \
    "79 $stopped
started and never finished:
  pressHangs() | exit=79 before-it-exited-itself"
expect "a stalled run leaves its simulator booted, keeps the lease, and leaves no marker" \
    "$(shutdowns) | $(PATH="$root/bin:$PATH" simlock list --leases | grep -c "dev_$sim") $(find "$repo/.build/test-sim" -name '*-stall' | wc -l | tr -d ' ')" \
    " | 1 0"

run STUB_DRIP=60 STUB_DRIP_LINE='[Sync] Starting sync %d'
expect "a hung test that keeps logging is still stopped" "$status $([ "$took" -lt 60 ] && echo before-it-exited-itself)" "79 before-it-exited-itself"

printf '%s\n' "Testing started" >"$root/xcodebuild.log"
run STUB_SPIN=120
expect "a run that stalls with no test running says so" "$status $(err)" \
    "79 $stopped
no test was running; the log's last lines show where it stood"

printf '%s\n' "◇ Test run started." "◇ Test slowSuite() started." >"$root/xcodebuild.log"
run STUB_DRIP=10 STUB_DRIP_LINE='◇ Test t%d() started.' STUB_RC=65
expect "a run that outlasts the window while tests keep starting is not stopped" "$status $(grep -c '^stopped xcodebuild' "$root/err")" "65 0"

printf '%s\n' "◇ Test run started." $'a byte that is not UTF-8: \xff' "◇ Test logsASet() started." >"$root/xcodebuild.log"
run LC_ALL=en_US.UTF-8 STUB_DRIP=10 STUB_DRIP_LINE='◇ Test t%d() started.' STUB_RC=65
expect "a log byte that is not UTF-8 does not make a run whose tests keep starting look stalled" "$status $(grep -c '^stopped xcodebuild' "$root/err")" "65 0"
run LC_ALL=en_US.UTF-8 STUB_SPIN=120
expect "a stalled run whose log holds such a byte still names the hung test" "$status $(err)" \
    "79 $stopped
started and never finished:
  logsASet()"

printf '%s\n' $'a byte that is not UTF-8: \xff' "◇ Test run started." "Test Suite 'All tests' passed at 2026-11-10 10:00:00.000." \
    "✔ Test run with 2 tests in 1 suite passed after 0.100 seconds." >"$root/xcodebuild.log"
run LC_ALL=en_US.UTF-8
expect "a passing run whose log holds such a byte passes" "$status" "0"

printf '%s\n' "◇ Test run started." "Test Suite 'All tests' passed at 2026-11-10 10:00:00.000." \
    "✔ Test run with 2 tests in 1 suite passed after 0.100 seconds." >"$root/xcodebuild.log"
run STUB_SPIN=10
expect "a passing run busy past the window after its end lines is not stopped" "$status $(grep -c '^stopped xcodebuild' "$root/err")" "0 0"

run WORKOUT_TEST_STALL_SECONDS=0
expect "WORKOUT_TEST_STALL_SECONDS under 1 exits 2" "$status $(cat "$root/err")" "2 WORKOUT_TEST_STALL_SECONDS must be at least 1: 0"

printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
