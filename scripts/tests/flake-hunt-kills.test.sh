#!/usr/bin/env bash
set -uo pipefail
# What a signal to scripts/flake-hunt.sh leaves running, at each stage of a hunt.

# shellcheck source=scripts/tests/flake-hunt-harness.sh
. "$(dirname "${BASH_SOURCE[0]}")/flake-hunt-harness.sh"

# Starts a hunt that stops at the first of its stages to wait, TERMs it once "$@" holds, and prints
# what is left of it.
term_when() {
    STUB_LOG=$root/swift.log STUB_RC=0 PATH="$root/bin:$PATH" \
        "$repo/scripts/flake-hunt.sh" --load 2 --repetitions 1 >"$root/out" 2>"$root/err" &
    hunt=$!
    for _ in $(seq 1 100); do "$@" && break; sleep 0.1; done
    loops_before=$(loops)
    kill -TERM "$hunt"; wait "$hunt" 2>/dev/null
    status=$?
    sleep 0.3
}
queued() { [ -s "$FAKE_HOSTGATE_LOG" ]; }
: >"$FAKE_HOSTGATE_LOG"
export FAKE_HOSTGATE_QUEUE=5
term_when queued
unset FAKE_HOSTGATE_QUEUE
expect "a queued hunt runs no busy loop, and a SIGTERM ends it before it builds" \
    "$status $loops_before $(loops) $(pgrep -f "$repo/scripts/flake-hunt.sh" | wc -l | tr -d ' ') $(wc -l <"$FAKE_HOSTGATE_LOG" | tr -d ' ')" "143 0 0 0 1"

export STUB_BUILD_HOLD=$root/building
building() { [ -s "$STUB_BUILD_HOLD" ]; }
term_when building
unset STUB_BUILD_HOLD
expect "a SIGTERM during the build ends the build" "$status $(settled "$(cat "$root/building")")" "143 0"

# Starts a hunt that leads its own process group, SIGKILLs that pid or group once "$@" holds, and sets
# left to the processes of the hunt still running 7 s later, past the queue's 5 s, and calls to what it
# asked swift for.
kill_when() {
    local how=$1
    shift
    rm -f "$root/holding" "$root/building" "$root/swift-ran"
    : >"$FAKE_HOSTGATE_LOG"
    set -m
    STUB_LOG=$root/swift.log STUB_RC=0 PATH="$root/logged-bin:$root/bin:$PATH" \
        "$repo/scripts/flake-hunt.sh" --load 2 --repetitions 1 >"$root/out" 2>"$root/err" &
    hunt=$!
    set +m
    for _ in $(seq 1 100); do "$@" && break; sleep 0.1; done
    sleep 0.5
    if [ "$how" = group ]; then kill -KILL -- "-$hunt"; else kill -KILL "$hunt"; fi
    wait "$hunt" 2>/dev/null
    sleep 7
    left=$(pgrep -f "$root/" | grep -vx $$ | wc -l | tr -d ' ')
    calls=$(cat "$root/swift-ran" 2>/dev/null | tr '\n' ' ')
    pkill -KILL -f "$root/" 2>/dev/null
}
mkdir -p "$root/logged-bin"
printf '#!/bin/sh\necho "$1" >>"%s/swift-ran"\nexec "%s/bin/swift" "$@"\n' "$root" "$root" >"$root/logged-bin/swift"
chmod +x "$root/logged-bin/swift"
testing() { [ -s "$root/holding" ]; }
for how in pid group; do
    FAKE_HOSTGATE_QUEUE=5 kill_when $how queued
    expect "a SIGKILL of a queued hunt's $how leaves nothing running and builds nothing" \
        "$(wc -l <"$FAKE_HOSTGATE_LOG" | tr -d ' ') $left ${calls:-none}" "1 0 none"
    STUB_BUILD_HOLD=$root/building kill_when $how eval '[ -s "$root/building" ]'
    expect "a SIGKILL of a building hunt's $how ends the build and starts no busy loop or test" "$left $calls" "0 build "
    STUB_HOLD=$root/holding kill_when $how testing
    expect "a SIGKILL of a testing hunt's $how ends its busy loops and tests" "$left $calls" "0 build test "
done

# The first --record is the starting script's, before the run has a pidfile for its watcher to reap.
mv "$repo/scripts/reap.sh" "$repo/scripts/real-reap.sh"
cat >"$repo/scripts/reap.sh" <<'STUB'
#!/bin/bash
if [ "$1" = --record ] && [ -z "${WORKOUT_RUN:-}" ]; then kill -KILL "$PPID"; exit 1; fi
exec "${0%/*}/real-reap.sh" "$@"
STUB
chmod +x "$repo/scripts/reap.sh"
STUB_HOLD=$root/holding kill_when pid true
expect "a SIGKILL before the hunt is recorded leaves nothing running" "$left $(grep -c test <<<"$calls")" "0 0"
FAKE_HOSTGATE_QUEUE=20 kill_when pid true
expect "a SIGKILL before a queued hunt is recorded takes it out of the queue" "$left ${calls:-none}" "0 none"

# hostgate also passes on a signal the starting script's group already got, so that script and the
# reap.sh it runs to end the hunt can each get a second one.
cat >"$repo/scripts/reap.sh" <<'STUB'
#!/bin/bash
if [ $# = 1 ] && [ "$PPID" -gt 1 ]; then kill -TERM "$PPID"; kill -TERM $$; fi
exec "${0%/*}/real-reap.sh" "$@"
STUB
rm -f "$root/building"
export STUB_BUILD_HOLD=$root/building
term_when building
unset STUB_BUILD_HOLD
expect "a second SIGTERM while the hunt ends its processes still ends the build" \
    "$status $(wc -l <"$root/building" | tr -d ' ') $(settled "$(cat "$root/building")")" "143 1 0"
mv "$repo/scripts/real-reap.sh" "$repo/scripts/reap.sh"

# hostgate passes on a SIGTERM that the hunt's group already got, so the hunt inside the slot gets two.
left=0
for round in $(seq 10); do
    rm -f "$root/building"
    STUB_BUILD_HOLD=$root/building FLAKE_HUNT_LOG=$root/burst.log WORKOUT_RUN=burst-$round \
        PATH="$root/bin:$PATH" \
        "$repo/scripts/flake-hunt.sh" --load 0 --repetitions 1 >"$root/out" 2>"$root/err" &
    hunt=$!
    for _ in $(seq 100); do [ -s "$root/building" ] && break; sleep 0.1; done
    sleep 0.2
    for _ in $(seq 20); do kill -TERM "$hunt" 2>/dev/null; done
    wait "$hunt" 2>/dev/null
    [ "$(settled "$(cat "$root/building")")" = 0 ] || left=$((left + 1))
    pkill -KILL -f "$root/" 2>/dev/null
done
expect "a second SIGTERM never keeps the hunt from ending its build" "$left" 0

printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
