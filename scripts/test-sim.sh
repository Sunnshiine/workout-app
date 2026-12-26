#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$0")/test-sim-usage.sh"

load1() { sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' || echo -; }

# stop_job PID STAMP: SIGTERM, then SIGKILL after WORKOUT_TEST_KILL_GRACE seconds, then waits for it. Each
# signal goes through signal_same, so it reaches only the process this script started, never a pid number
# reused since. An empty STAMP means a signal came between the launch and its stamp read, milliseconds
# ago, so a stamp read now is as good.
stop_job() {
  local stamp=${2:-$(proc_stamp "$1")} tenths
  signal_same TERM "$1" "$stamp"
  for ((tenths = 0; tenths < ${WORKOUT_TEST_KILL_GRACE:-10} * 10; tenths++)); do
    same_process "$1" "$stamp" || break
    sleep 0.1
  done
  signal_same KILL "$1" "$stamp"
  wait "$1" 2>/dev/null
}

# Stops the build, every watcher, then the test run, on every exit, so nothing this script started
# outlives it. A background job ignores the terminal's SIGINT, so a build or run stopped midway stops
# here. A watcher this script cannot signal is left to quit once the run has, rather than waited on.
stop_run() {
  [ -z "${slot_job:-}" ] || stop_job "$slot_job" "${slot_job_stamp:-}"
  slot_job=
  [ -z "${watchdog:-}" ] || { signal_same TERM "$watchdog" "$watchdog_stamp" && wait "$watchdog"; } 2>/dev/null
  watchdog=
  [ -z "${watcher:-}" ] || { signal_same TERM "$watcher" "$watcher_stamp" && wait "$watcher"; } 2>/dev/null
  watcher=
  [ -z "${run_pid:-}" ] || stop_job "$run_pid" "$run_stamp"
  run_pid=
}

# Runs on the caller's lease, renewed with its own TTL so a verify lease keeps its length, else leases a
# detached device that Simlock keeps WORKOUT_TEST_LEASE_MINUTES past the run's end, for the next run: a
# release deletes the device, and its replacement costs the host a first boot. Sets sim, run_lease,
# run_lease_minutes, and run_lease_mode.
run_lease() {
  local held ttl
  held=$(own_lease "$1") || exit
  if [ -n "$held" ]; then
    read -r sim run_lease ttl _ run_lease_mode <<< "$held"
    fits_lease_mode "$run_lease" "$run_lease_mode" "this test run"
    renew_lease "$run_lease"
    run_lease_minutes=$(((ttl + 59999) / 60000))
    [ -n "$1" ] || echo "simulator $sim (your Simlock lease $run_lease, $run_lease_mode)" >&2
    return 0
  fi
  echo "leasing a $WORKOUT_LEASE_MODE $sim_device simulator on iOS $sim_runtime from Simlock, kept $WORKOUT_TEST_LEASE_MINUTES min after the run for your next run (WORKOUT_TEST_LEASE_MINUTES)" >&2
  detached_lease "${WORKOUT_TEST_LEASE_MINUTES}m"
  run_lease=$lease_id run_lease_minutes=$WORKOUT_TEST_LEASE_MINUTES run_lease_mode=$lease_mode
  echo "simulator $sim (Simlock lease $run_lease, $run_lease_mode)" >&2
}

# Renews the lease while this script lives. It holds no fd of the script's, so neither the simulator's
# lock nor a build slot, and it stops once the script is gone, so a SIGKILLed run's lease lapses.
start_heartbeat() {
  local born nap='' nap_stamp
  born=$(proc_stamp $$)
  (
    trap '[ -z "$nap" ] || signal_same TERM "$nap" "$nap_stamp"; exit 0' TERM
    exec 6>&- 7>&- 8>&- 9>&- >/dev/null 2>&1
    while sleep "$WORKOUT_LEASE_RENEW_SECONDS" & nap=$! nap_stamp=$(proc_stamp $!); wait "$nap"; nap=''; same_process $$ "$born"; do
      simlock lease renew "$run_lease" || exit 3
    done
  ) &
  heartbeat=$!
  heartbeat_stamp=$(proc_stamp "$heartbeat")
}

# Exits 69 when Simlock took the lease back while the script ran: a heartbeat renew failed, or the
# caller's lease is gone or another.
lease_kept() {
  local beat=0 held
  kill -0 "$heartbeat" 2>/dev/null || wait "$heartbeat" || beat=$?
  held=$(own_lease) || exit
  [ "$beat" != 3 ] && [ "$(awk '{print $2}' <<< "$held")" = "$run_lease" ] || simlock_refusal 14 ""
}

# Renews the lease so its keep window starts now. The lease may be the one an agent designs on, so a run
# never releases it, even after a fault. A lease another run held the simulator of is that run's to renew.
end_run_lease() {
  [ -z "$heartbeat" ] || { signal_same TERM "$heartbeat" "$heartbeat_stamp" && wait "$heartbeat" 2>/dev/null; heartbeat=; } || true
  [ -n "$run_lease" ] && [ -n "${claimed_sim:-}" ] || return 0
  simlock lease renew "$run_lease" >/dev/null 2>&1 7>&- 8>&- 9>&- || return 0
  [ -n "$named" ] || echo "kept simulator $sim (Simlock lease $run_lease, $run_lease_mode) for $run_lease_minutes min for your next run; simlock release $run_lease gives it back now" >&2
}

finish() {
  local rc=$? counts="- - -" passed failed expected shown=- result
  # A second signal would end finish before stop_run, and leave xcodebuild unbounded. A signal during the
  # build lands here under set -e, where stop_job's failed SIGKILL would end finish without a result line.
  trap '' INT TERM HUP ALRM
  set +e
  stop_run
  [ -z "$stamp" ] || rm -f "$logs/$stamp-idle" "$logs/$stamp-stall"
  if [ -n "$bundle" ] && [ -d "$bundle" ]; then
    shown=$bundle
    counts=$(xcrun xcresulttool get test-results summary --path "$bundle" --compact 2>/dev/null | python3 -c '
import json, sys
s = json.load(sys.stdin)
print(s["passedTests"], s["failedTests"], s["expectedFailures"])' 2>/dev/null) || counts="- - -"
    grep -q 'does not match reference' "$log" 2>/dev/null && echo "snapshot diffs: scripts/snapshot-diffs.sh $bundle"
  fi
  read -r passed failed expected <<< "$counts"
  result="test-sim: suite=${suite:--} passed=$passed failed=$failed expected=$expected exit=$rc load1=$load_start/$(load1) bundle=$shown"
  if [ -n "$stamp" ]; then
    {
      [ -z "$(tail -c 1 "$logs/$stamp-test.log")" ] || echo
      echo "$result"
    } 2>/dev/null >>"$logs/$stamp-test.log" || true
  fi
  end_run_lease "$rc"
  echo "$result"
  exit "$rc"
}

load_start=$(load1)
suite=
bundle=
stamp=
named=
run_lease=
run_lease_mode=
heartbeat=
heartbeat_stamp=
slot_job=
slot_job_stamp=
run_pid=
run_stamp=
watchdog=
watchdog_stamp=
watcher=
watcher_stamp=
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
# A caller's bound such as perl -e 'alarm N' sends SIGALRM, which would otherwise end the script with
# finish reading exit=0 for a run stop_run cut short.
trap 'echo "test-sim: stopped by SIGALRM, most likely a caller'"'"'s alarm bound, before the test run ended" >&2; exit 142' ALRM

repo=$(cd "$(dirname "$0")/.." && pwd)
lease_mode_set=${WORKOUT_LEASE_MODE:+1}
. "$repo/scripts/sim-lock.sh"
. "$repo/scripts/compile-cache.sh"
. "$repo/scripts/lean-build.sh"
. "$repo/scripts/same-process.sh"
. "$repo/scripts/sandbox-preflight.sh"
. "$repo/scripts/test-run-idle.sh"
host_knob WORKOUT_TEST_ALLOWANCE 60 1
host_knob WORKOUT_TEST_MAX_ALLOWANCE 300 1
host_knob WORKOUT_TEST_RUN_LIMIT 3600 1
host_knob WORKOUT_TEST_KILL_GRACE 10 1
host_knob WORKOUT_TEST_LEASE_MINUTES 10 1
host_knob WORKOUT_LEASE_RENEW_SECONDS 60 1
host_knob WORKOUT_TEST_IDLE_SECONDS 300 1
host_knob WORKOUT_TEST_IDLE_POLL_SECONDS 15 1
host_knob WORKOUT_TEST_STALL_SECONDS 600 1
project=$repo/WorkoutTracker.xcodeproj
build=1
sim=${SIM:-}
targets=()
ui=0

while [ $# -gt 0 ]; do
  case $1 in -*) ;; *) suite=${suite:+$suite,}$1 ;; esac
  case $1 in
    --no-build) build=0 ;;
    --sim) [ $# -ge 2 ] || usage; sim=$2; shift ;;
    -*) usage ;;
    unit) targets+=(-only-testing:WorkoutTrackerTests) ;;
    visual) targets+=(-only-testing:WorkoutTrackerSnapshotTests) ;;
    ui) targets+=(-only-testing:WorkoutTrackerUITests); ui=1 ;;
    all) targets+=(-only-testing:WorkoutTrackerTests -only-testing:WorkoutTrackerSnapshotTests -only-testing:WorkoutTrackerUITests); ui=1 ;;
    WorkoutTrackerUITests*) targets+=("-only-testing:$1"); ui=1 ;;
    *) targets+=("-only-testing:$1") ;;
  esac
  shift
done
[ ${#targets[@]} -gt 0 ] || usage
# ActionButtonDictationUITests locks the screen to read the Live Activity card. Its tests skip unless
# TEST_RUNNER_WORKOUT_ACTION_BUTTON=1, so only then does a selection that reaches it lease full, and a
# set WORKOUT_LEASE_MODE wins over that (ADR-0025).
if [ -z "$lease_mode_set" ] && [ "${TEST_RUNNER_WORKOUT_ACTION_BUTTON:-}" = 1 ]; then
  for target in "${targets[@]#-only-testing:}"; do
    case $target in WorkoutTrackerUITests | WorkoutTrackerUITests/ActionButtonDictationUITests*) WORKOUT_LEASE_MODE=full ;; esac
  done
fi
bundles=$(printf '%s\n' "${targets[@]#-only-testing:}" | cut -d/ -f1 | sort -u)
xctest_ends=$(wc -l <<< "$bundles" | tr -d ' ')
swift_testing_ends=$(grep -cxE 'WorkoutTracker(Snapshot)?Tests' <<< "$bundles" || true)

need_simlock
[ $build = 0 ] || check_sandbox_report "test-sim.sh will not start the build: the SwiftLint build plug-in would hang until the operator clears the finding above, by restarting sandboxd while no simulator lease is held, or by rebooting. Until then --no-build runs the tests on the app already built."
named=$sim
run_lease "$named"
start_heartbeat
claim_sim "$sim" "test-sim.sh run" "$build"
[ $ui = 0 ] || "$repo/scripts/sim-keyboard.sh" ensure "$sim"
destination="platform=iOS Simulator,id=$sim"

logs=$repo/.build/test-sim
mkdir -p "$logs"
stamp=$(date +%Y%m%d-%H%M%S)-$$

if [ $build = 1 ]; then
  rc=0
  # The build runs as a job this script waits on, so a signal stops it at once rather than once it ends.
  slot_stoppable=1
  with_build_slot --log "$logs/$stamp-build.log" xcodebuild build-for-testing -project "$project" -scheme WorkoutTracker \
    -destination "$destination" -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO \
    ${compile_cache_settings[@]+"${compile_cache_settings[@]}"} "${lean_build_settings[@]}" || rc=$?
  [ $rc != 75 ] || [ -e "$logs/$stamp-build.log" ] || exit 75
  [ $rc = 0 ] || { grep -m 20 -E "error:|BUILD FAILED" "$logs/$stamp-build.log" >&2 || true; echo "build log: $logs/$stamp-build.log" >&2; exit 65; }
fi

xctestrun=$(for plist in ~/Library/Developer/Xcode/DerivedData/WorkoutTracker-*/info.plist; do
  if [ "$(plutil -extract WorkspacePath raw "$plist")" = "$project" ]; then
    ls -t "$(dirname "$plist")"/Build/Products/WorkoutTracker_iphonesimulator*.xctestrun 2>/dev/null
  fi
done | head -1) || true
[ -n "$xctestrun" ] || { echo "no xctestrun for $project; run without --no-build" >&2; exit 65; }

log=$logs/$stamp-test.log
echo "log: $log"
bundle=$logs/$stamp.xcresult
echo "bundle: $bundle"
set +e
xcodebuild test-without-building -xctestrun "$xctestrun" -destination "$destination" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance "$WORKOUT_TEST_ALLOWANCE" \
  -maximum-test-execution-time-allowance "$WORKOUT_TEST_MAX_ALLOWANCE" \
  -collect-test-diagnostics never -resultBundlePath "$bundle" CODE_SIGNING_ALLOWED=NO "${targets[@]}" > "$log" 2>&1 6>&- 7>&- 8>&- 9>&- &
run_pid=$!
run_stamp=$(proc_stamp "$run_pid")
# A run that never ends holds its simulator for good, as xcodebuild idling after its last test did.
# finish stops the watchdog; after a SIGKILL of this script it runs on and still bounds xcodebuild.
"$repo/scripts/test-run-watchdog.pl" "$WORKOUT_TEST_RUN_LIMIT" "$WORKOUT_TEST_KILL_GRACE" "$run_pid" \
  "$run_stamp" "$log.overran" \
  </dev/null >/dev/null 2>&1 6>&- 7>&- 8>&- 9>&- &
watchdog=$!
watchdog_stamp=$(proc_stamp "$watchdog")
idle_mark=$logs/$stamp-idle
stall_mark=$logs/$stamp-stall
watch_run "$run_pid" "$run_stamp" &
watcher=$!
watcher_stamp=$(proc_stamp "$watcher")
wait "$run_pid"
rc=$?
run_pid=
stop_run
if [ -e "$log.overran" ]; then
  rm -f "$log.overran"
  echo "the test run outlived WORKOUT_TEST_RUN_LIMIT ($WORKOUT_TEST_RUN_LIMIT s), so it was stopped; the log's last lines show where it stood: $log" >&2
  exit 124
fi
if [ -e "$stall_mark" ]; then
  lease_kept
  echo "stopped xcodebuild test-without-building: no test started or finished for $WORKOUT_TEST_STALL_SECONDS s (WORKOUT_TEST_STALL_SECONDS); log: $log" >&2
  unfinished=$(LC_ALL=C awk -v mode=unfinished -f "$repo/scripts/test-log.awk" "$log")
  if [ -n "$unfinished" ]; then
    printf 'started and never finished:\n%s\n' "$(sed 's/^/  /' <<< "$unfinished")" >&2
  else
    echo "no test was running; the log's last lines show where it stood" >&2
  fi
  exit 79
fi
fault=
if [ -e "$idle_mark" ]; then
  rm -f "$idle_mark"
  echo "stopped xcodebuild test-without-building: no output and almost no CPU for $WORKOUT_TEST_IDLE_SECONDS s after its last test finished (WORKOUT_TEST_IDLE_SECONDS)" >&2
  rc=0
  [ -z "$(LC_ALL=C awk -v mode=failures -f "$repo/scripts/test-log.awk" "$log")" ] || rc=65
else
  # What xcodebuild prints when CoreSimulator or the test runner breaks rather than the app (#537, #908).
  # "Early unexpected exit" only from the XCTest runner; the app crashing at launch prints it too.
  fault=$([ $rc = 0 ] || grep -m1 -oE 'did not return a process handle nor launch error|Simulator device failed to launch|com\.apple\.CoreSimulator\.SimError|The test runner failed to initialize for UI testing|Lost connection to testmanagerd|-Runner \([0-9]+\) encountered an error \(Early unexpected exit' "$log") || true
  # A simulator that shuts down mid-run SIGTERMs the app; xcodebuild restarts past it, and only the
  # result bundle names the signal. An app's own crash is abrt, segv, trap or kill.
  [ $rc = 0 ] || [ -n "$fault" ] || fault=$(xcrun xcresulttool get test-results tests --path "$bundle" --compact 2>/dev/null \
    | grep -m1 -o 'Test crashed with signal term') || true
fi
ls -t "$logs" | sed -nE 's/^([0-9]{8}-[0-9]{6}(-[0-9]+)?)(-build\.log|-test\.log|\.xcresult|-diffs)$/\1/p' \
  | awk '!seen[$0]++' | tail -n +6 | while IFS= read -r old; do
    files=()
    for file in "$logs/$old-build.log" "$logs/$old-test.log" "$logs/$old.xcresult" "$logs/$old-diffs"; do
      [ ! -e "$file" ] || files+=("$file")
    done
    case $(tail -n 1 "$logs/$old-test.log" 2>/dev/null) in
      "test-sim: "*) quiet=30 ;;
      *) quiet=1440 ;;
    esac
    [ -z "$(find "${files[@]}" -maxdepth 0 -mmin -$quiet)" ] && rm -rf "${files[@]}"
  done
set -e
if [ -n "$fault" ]; then
  simlock simctl shutdown "$sim" >/dev/null 2>&1 || true
  echo "simulator fault, not a test result: xcodebuild reported \"$fault\". Shut $sim down so the next run boots it fresh; rerun the same command, and if it faults again, release its Simlock lease and lease another" >&2
  rc=69
fi
lease_kept
if ! "$repo/scripts/test-log-summary.sh" "$log"; then
  [ $rc = 0 ] || { echo "xcodebuild exited $rc before the test run finished; the lines above and the log say why" >&2; exit $rc; }
  echo "no tests ran; check the selection (${targets[*]})" >&2
  exit 65
fi
exit $rc
