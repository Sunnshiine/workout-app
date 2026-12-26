# shellcheck shell=bash
# Sourced by test-sim.sh: the watcher that stops the test run once no test makes progress, or once it
# sits idle after its last test. Reads $repo, $log, $xctest_ends, $swift_testing_ends, $stall_mark and
# $idle_mark from test-sim.sh, and signals through same-process.sh.

# True once every selected bundle printed its end line: XCTest's top suite for each, and Swift Testing's
# run for each that has Swift Testing tests. Every awk that reads the log runs in the C locale, because in a
# UTF-8 one macOS's awk aborts on a byte that is not UTF-8.
tests_ended() {
  LC_ALL=C awk -v xctest="$xctest_ends" -v swift="$swift_testing_ends" '
    { gsub(/\033\[[0-9;]*m/, ""); sub("^\342\200\213", "") }
    /^Test Suite \047(All|Selected) tests\047 (passed|failed)/ { x++ }
    /Test run with .* (passed|failed) after/ { s++ }
    END { exit !(x >= xctest && s >= swift) }' "$log"
}

# CPU seconds xcodebuild ($1) and its running descendants have used, then their pids in order. ps shows an
# exited child its parent has not reaped as a zombie with no CPU, so zombies are left out.
tree_cpu() {
  ps -A -o pid=,ppid=,stat=,time= | awk -v root="$1" '
    $3 ~ /^Z/ { next }
    { t = $4; d = 0
      if (t ~ /-/) { split(t, a, "-"); d = a[1]; t = a[2] }
      n = split(t, p, ":"); s = 0
      for (i = 1; i <= n; i++) s = s * 60 + p[i]
      cpu[$1] = s + d * 86400; parent[$1] = $2 }
    END { tree[root] = 1; grew = 1
      while (grew) { grew = 0; for (k in parent) if (!(k in tree) && (parent[k] in tree)) { tree[k] = 1; grew = 1 } }
      for (k in tree) print k, cpu[k] }' | sort -n | awk '{ total += $2; pids = pids " " $1 } END { printf "%.2f%s\n", total, pids }'
}

# stop_marked MARK PID STAMP: creates MARK, sends SIGTERM, then SIGKILL 5 s later, and ends the watcher.
stop_marked() {
  same_process "$2" "$3" || exit 0
  : >"$1"
  signal_same TERM "$2" "$3"
  for _ in 1 2 3 4 5 6 7 8 9 10; do same_process "$2" "$3" || exit 0; sleep 0.5; done
  signal_same KILL "$2" "$3"
  exit 0
}

# Until every end line is in the log, WORKOUT_TEST_STALL_SECONDS of polls with no new test event stop the
# run. Only test events count, since a hung app can spin or keep logging. The window adds up polls rather
# than reading a clock, so a host that sleeps mid-run does not use it up.
#
# xcodebuild has sat for half an hour after its last test, waiting on nothing. Once every end line is in
# the log, a window of WORKOUT_TEST_IDLE_SECONDS with no output and under 1% of a CPU stops it. Before
# then its tree says nothing: the test runner and the app are launchd_sim's children, not xcodebuild's.
# The window is idle only when xcodebuild's tree holds the same pids at both ends and their CPU grew by
# under 1% of it, without falling: a descendant that started or exited inside it was work, and a sum that
# fell means a pid passed to another process. So a hung tree whose descendants come and go without pause
# is never idle, and only WORKOUT_TEST_RUN_LIMIT ends it: ps shows no CPU for a child that started and
# exited between polls, not even with -S, so that tree reads the same as one working in short children. A
# watcher whose script was killed keeps bounding xcodebuild ($1, started at $2), and exits once that
# process is gone; it signals a pid only while the pid still names that process, its own poll's sleep
# included.
watch_run() {
  local pid=$1 born=$2 events=0 seen quiet=0 size='' since='' cpu now_size now_cpu nap='' nap_stamp
  exec 6>&- 7>&- 8>&- 9>&- >/dev/null 2>&1
  trap '[ -z "$nap" ] || signal_same TERM "$nap" "$nap_stamp"; exit 0' TERM
  while sleep "$WORKOUT_TEST_IDLE_POLL_SECONDS" & nap=$! nap_stamp=$(proc_stamp $!); wait "$nap"; nap=''; same_process "$pid" "$born"; do
    if ! tests_ended; then
      seen=$(LC_ALL=C awk -v mode=events -f "$repo/scripts/test-log.awk" "$log")
      quiet=$((quiet + WORKOUT_TEST_IDLE_POLL_SECONDS))
      [ "$seen" = "$events" ] || events=$seen quiet=0
      [ "$quiet" -lt "$WORKOUT_TEST_STALL_SECONDS" ] || stop_marked "$stall_mark" "$pid" "$born"
      continue
    fi
    now_size=$(wc -c <"$log")
    now_cpu=$(tree_cpu "$pid") || { since=''; continue; }
    if [ -z "$since" ] || [ "$now_size" != "$size" ]; then
      size=$now_size since=$SECONDS cpu=$now_cpu
      continue
    fi
    [ $((SECONDS - since)) -ge "$WORKOUT_TEST_IDLE_SECONDS" ] || continue
    if [ "${now_cpu#* }" = "${cpu#* }" ] &&
      awk -v start="${cpu%% *}" -v end="${now_cpu%% *}" -v window="$WORKOUT_TEST_IDLE_SECONDS" 'BEGIN { exit !(end >= start && end - start < window / 100) }'; then
      stop_marked "$idle_mark" "$pid" "$born"
    fi
    since=$SECONDS cpu=$now_cpu
  done
}
