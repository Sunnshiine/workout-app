#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: scripts/flake-hunt.sh [--repetitions N] [--load N] [FILTER]
Repeats every `swift test` test (or those matching FILTER) until one fails, up to N repetitions
each (default 200), while N busy-loop processes (default three per core) hold the CPU. Timing
races that pass on a quiet machine fail here within a few hundred repetitions.
Starts the busy loops and the test process each in its own process group and records them as run
WORKOUT_RUN (default flake-hunt-<pid>), so scripts/reap.sh <run> ends this hunt's processes and their
children and no other's, even after a kill -9 of this script.
Holds one of the host's build slots (scripts/build-slot.sh) from the build to the last repetition, so a
long hunt leaves the rest of the host one slot fewer until it ends. The busy loops start inside it.
Exits 0 when every repetition passed, 1 when a test failed or the busy loops could not be recorded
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
  . "$repo/scripts/same-process.sh"
  slot_job= slot_job_stamp=
  stop_slot_job() {
    [ -n "$slot_job" ] || return 0
    # A signal can land between the launch and its stamp read.
    signal_same TERM "$slot_job" "${slot_job_stamp:-$(proc_stamp "$slot_job")}" || true
    wait "$slot_job" 2>/dev/null || true
  }
  trap stop_slot_job EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  slot_stoppable=1
  rc=0
  with_build_slot env FLAKE_HUNT_LOG="$log" WORKOUT_RUN="$run" "$repo/scripts/flake-hunt.sh" ${args[@]+"${args[@]}"} </dev/null || rc=$?
  exit "$rc"
fi
log=$FLAKE_HUNT_LOG run=$WORKOUT_RUN
unset FLAKE_HUNT_LOG

build=
trap '[ -z "$build" ] || kill -- "-$build" 2>/dev/null || true; "$repo/scripts/reap.sh" "$run" >/dev/null 2>&1 || true' EXIT
set -m
"$repo/scripts/build-slot.sh" --as flake-hunt.sh --log "$log" swift build --build-tests </dev/null &
build=$!
set +m
wait "$build" || {
  build=
  # Without a log the build never started: the host stayed busy (75), which is no build failure.
  [ -e "$log" ] || exit 75
  grep -m 20 -E "error:" "$log" >&2 || true; echo "build log: $log" >&2; exit 65; }
build=

echo "run: $run ($repo/scripts/reap.sh $run ends its processes)"
hogs=()
set -m
for (( i = 0; i < load; i++ )); do
  yes >/dev/null &
  hogs+=($!)
done
set +m
[ ${#hogs[@]} = 0 ] || "$repo/scripts/reap.sh" --record "$run" "${hogs[@]}" || {
  # Nothing recorded them, so the EXIT trap's reap cannot find them.
  kill "${hogs[@]}" 2>/dev/null || true
  exit 1
}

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
