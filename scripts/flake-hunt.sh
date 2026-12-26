#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: scripts/flake-hunt.sh [--repetitions N] [--load N] [FILTER]
Repeats every `swift test` test (or those matching FILTER) until one fails, up to N repetitions
each (default 200), while N busy-loop processes (default three per core) hold the CPU. Timing
races that pass on a quiet machine fail here within a few hundred repetitions.
Runs the hunt, each busy loop and the test process in process groups of their own and records them as
run WORKOUT_RUN (default flake-hunt-<pid>), so scripts/reap.sh <run> ends this hunt's processes and
their children and no other's. A kill -9 of this script, or of its process group, ends them the same
way within a second or two, whether the hunt was queued, building or testing.
Holds one of the host's build slots (scripts/build-slot.sh) from the build to the last repetition, so a
long hunt leaves the rest of the host one slot fewer until it ends. The busy loops start inside it.
Exits 0 when every repetition passed, 1 when a test failed or its processes could not be recorded
(it ends them first), 2 on a usage error or a WORKOUT_RUN that is not a run name (scripts/reap.sh),
65 when the build failed or no test ran, 75 when no slot came free or free disk stays under
WORKOUT_DISK_FLOOR (scripts/build-slot.sh).
EOF
  exit 2
}

args=("$@")
repetitions=200
load=$(( $(sysctl -n hw.ncpu) * 3 ))
filter=()
while [ $# -gt 0 ]; do
  case $1 in
    --repetitions) repetitions=$2; shift ;;
    --load) load=$2; shift ;;
    -*) usage ;;
    *) filter=(--filter "$1") ;;
  esac
  shift
done

repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"

# The hunt runs itself again inside the slot, with the log path it chose here. HOSTGATE_SLOT cannot
# mark that second run, because a host without hostgate never sets it.
if [ -z "${FLAKE_HUNT_LOG:-}" ]; then
  run=${WORKOUT_RUN:-flake-hunt-$$}
  "$repo/scripts/reap.sh" --check "$run"
  # The pid keeps two hunts started in the same second from sharing a log, which would read as a build.
  log=$repo/.build/flake-hunt/$(date +%Y%m%d-%H%M%S)-$$.log
  mkdir -p "$(dirname "$log")"
  echo "log: $log"
  . "$repo/scripts/sim-lock.sh"
  job= watcher=
  # hostgate passes on a signal the group already got, and a second one would end this function early. So
  # it ignores them, and the watcher outlives the reap in case one lands before it does.
  end_hunt() {
    trap '' INT TERM HUP
    "$repo/scripts/reap.sh" "$run" >/dev/null 2>&1 || [ -z "$job" ] || kill -- "-$job" 2>/dev/null || true
    [ -z "$watcher" ] || kill "$watcher" 2>/dev/null || true
    [ -n "$job" ] || return 0
    for _ in $(seq 50); do kill -0 -- "-$job" 2>/dev/null || break; sleep 0.1; done
  }
  trap end_hunt EXIT
  trap 'trap "" INT TERM HUP; exit 130' INT
  trap 'trap "" INT TERM HUP; exit 143' TERM
  trap 'trap "" INT TERM HUP; exit 129' HUP
  set -m
  # A SIGKILL runs no trap, so this process, in a group of its own, reaps the run once its parent dies.
  # It reads its parent's pid rather than ps, which shows a killed script nobody waited on as alive.
  python3 -I -S -c 'import os, sys, time
while os.getppid() == int(sys.argv[1]): time.sleep(0.5)
os.execv(sys.argv[2], sys.argv[2:])' "$$" "$repo/scripts/reap.sh" "$run" </dev/null >/dev/null 2>&1 6>&- &
  watcher=$!
  # The job asks for a slot only once it is recorded, so a kill before that leaves the watcher nothing to
  # miss: the pipe's one writer is this script, and its end closes the pipe.
  gate=$(mktemp -d)
  mkfifo "$gate/pipe"
  exec 8<>"$gate/pipe" 9<"$gate/pipe"
  rm -r "${gate:?}"
  {
    read -r _ <&9 || exit 1
    exec 9<&-
    with_build_slot --unmetered env FLAKE_HUNT_LOG="$log" WORKOUT_RUN="$run" "$repo/scripts/flake-hunt.sh" ${args[@]+"${args[@]}"}
  } </dev/null 8>&- &
  job=$!
  set +m
  "$repo/scripts/reap.sh" --record "$run" "$job" 8>&- 9<&- || exit 1
  echo >&8
  exec 8>&- 9<&-
  rc=0
  wait "$job" || rc=$?
  job=
  exit "$rc"
fi
log=$FLAKE_HUNT_LOG run=$WORKOUT_RUN
unset FLAKE_HUNT_LOG

hogs=()
# Ends its children by their groups and leaves the run's pidfile, which also names this script's own
# group, to the script that started it. The job table, unlike a variable set on the next line, names a
# child from the moment it starts. hostgate passes on a SIGTERM the group already got, and without a
# TERM trap the second one ends bash before its EXIT trap has killed anything.
trap 'trap "" TERM; for child in $(jobs -pr); do kill -- "-$child" 2>/dev/null || true; done' EXIT
trap 'trap "" TERM; exit 143' TERM
set -m
"$repo/scripts/build-slot.sh" --as flake-hunt.sh --log "$log" swift build --build-tests </dev/null &
build=$!
set +m
"$repo/scripts/reap.sh" --record "$run" "$build" 2>/dev/null || true
wait "$build" || {
  # Without a log the build never started: the host stayed busy (75), which is no build failure.
  [ -e "$log" ] || exit 75
  grep -m 20 -E "error:" "$log" >&2 || true; echo "build log: $log" >&2; exit 65; }

echo "run: $run ($repo/scripts/reap.sh $run ends its processes)"
set -m
for (( i = 0; i < load; i++ )); do
  yes >/dev/null &
  hogs+=($!)
done
set +m
[ ${#hogs[@]} = 0 ] || "$repo/scripts/reap.sh" --record "$run" "${hogs[@]}" || exit 1

rm -f "${log%.log}-swift-testing.xml"
set +e -m
"$repo/scripts/build-slot.sh" --as flake-hunt.sh --log "$log" \
  swift test --skip-build ${filter[@]+"${filter[@]}"} --repeat-until fail --maximum-repetitions "$repetitions" \
  --xunit-output "${log%.log}.xml" </dev/null &
tests=$!
set +m
# A test process that already ended, as one that matched no test can, leaves nothing to reap.
"$repo/scripts/reap.sh" --record "$run" "$tests" 2>/dev/null || true
wait "$tests"
rc=$?
set -e
# Swift Testing counts its tests in a -swift-testing sibling of the xunit path. XCTest writes that
# path only under --parallel, so its count is the log's Executed line, which the summary awk reads.
if [ "$rc" -eq 0 ] && ! grep -qs '<testsuite [^>]*tests="[1-9]' "${log%.log}-swift-testing.xml" &&
  ! awk -f "$repo/scripts/test-log-summary.awk" "$log" >/dev/null; then
  echo "flake-hunt: no test ran${filter[1]+; no test matches ${filter[1]}}; see $log" >&2
  exit 65
fi

if [ "$rc" -eq 0 ]; then
  "$repo/scripts/test-log-summary.sh" "$log"
else
  "$repo/scripts/test-log-summary.sh" --cause "$log"
fi
exit $(( rc == 0 ? 0 : 1 ))
