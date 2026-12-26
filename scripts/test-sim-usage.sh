# shellcheck shell=bash
usage() {
  cat >&2 <<'EOF'
Usage: scripts/test-sim.sh [--no-build] [--sim UDID] <unit|visual|ui|all|TEST-ID>...
  unit     WorkoutTrackerTests (the `swift test` suites plus the UIKit-only ones, hosted in the app)
  visual   WorkoutTrackerSnapshotTests (ADR-0007 gate)
  ui       WorkoutTrackerUITests
  TEST-ID  any -only-testing identifier, e.g.
           WorkoutTrackerUITests/WorkoutTrackerUISmokeTests/testCurrentSessionLogsFirstSetAndAdvancesActiveSet
Builds once with build-for-testing, then runs every requested suite in one test-without-building
session from the xctestrun file. --no-build reuses the last build when only the selection changed.
Prints the test log path before the run starts. The summary at the end holds the run counts, the
first three issues each test recorded with the values each one compared, every failing test, the
open issue whose title names each failing test, and any error or crash that stopped xcodebuild
before the run finished.
The simulator comes from Simlock (.agents/skills/simlock/SKILL.md): an iPhone 17 Pro on iOS 27.0.
A run uses the lease your Simlock identity holds, such as verify's. Holding none, it takes a detached
lease, slim unless WORKOUT_LEASE_MODE=full asks for a full one, and keeps it
WORKOUT_TEST_LEASE_MINUTES (10) after the run so your next run reuses the device, because a released
device is deleted and its replacement costs the host a first boot. The run renews
the lease every WORKOUT_LEASE_RENEW_SECONDS (60) while it lives and once as it ends, never shortening
it, then names the lease and `simlock release <id>` to give it back sooner; a SIGKILLed run's lease
lapses after its TTL. With TEST_RUNNER_WORKOUT_ACTION_BUTTON=1, which runs
ActionButtonDictationUITests instead of skipping them, a selection that reaches that class (ui, all,
the WorkoutTrackerUITests bundle, or a test ID under it) asks for full unless WORKOUT_LEASE_MODE is
set. A run asking for full refuses (exit 2) a held slim lease, naming the release that frees it.
--sim UDID (or SIM=UDID) names that lease's simulator, and refuses (exit 2) any other UDID. A run
never releases a lease. Exits 78 when simlock is not on PATH. Refuses
(exit 75) while another test-sim.sh run holds the simulator, or a verify run whose app on it was used
in the last WORKOUT_LEASE_MINUTES (60). Waits while the host is busy,
saying why once a minute: in Simlock's queue for a simulator, while free memory
(kern.memorystatus_level, percent) is under WORKOUT_MEM_FLOOR (25; 0 turns it off), and to build
while free disk on the checkout's or HOME's volume is under WORKOUT_DISK_FLOOR (5120 MB; 0 turns it
off). Gives up with exit 75 after WORKOUT_ADMIT_WAIT seconds (540) in either wait. The build alone
runs in a host-wide hostgate slot (scripts/build-slot.sh --help), which can wait too and exit 75;
the test run takes none.
A selection that includes WorkoutTrackerUITests first runs scripts/sim-keyboard.sh ensure, which
turns off the keyboard preference that hides the software keyboard and prints one `keyboard:` line.
Every test run writes a result bundle and prints its path. A run's files in .build/test-sim are
<stamp>-build.log, <stamp>-test.log, <stamp>.xcresult, and <stamp>-diffs, and its test log ends
with its result line. Each run keeps the five runs written last and deletes an older run's files
when its test log ends with a result line and none of them changed in the last 30 minutes, or
when none of them changed in the last 24 hours, as for a run killed before its result line
(SIGKILL, power loss). Copy a bundle or diff you cite into your proof directory, since only five
runs are kept.
Before a build, and before it leases a simulator, `hostgate check --only sandbox-report` runs: a
failing finding, stuck macOS sandbox reporting, would hang the build at the SwiftLint plug-in until
the operator clears it, so the run prints the finding and its remedy and exits 75. Without hostgate,
or with one older than scripts/hostgate-version, the build's slot says so once and the build goes
ahead. When the check exits otherwise, a broken install's exit 1 with no finding included, or runs
past WORKOUT_SANDBOX_CHECK_SECONDS (12), it prints one WARNING line and builds anyway. --no-build
skips the check.
Exits 65 when the build fails, after printing up to 20 of its error lines, then `build log: <path>`,
on stderr.
Exits 69 when xcodebuild failed and its log shows a simulator fault rather than a test result, such as
a launch that returned no process handle, a CoreSimulator SimError, or a test the simulator's
shutdown killed with SIGTERM, or when Simlock took the lease back mid-run. After a fault it shuts the
simulator down and keeps the lease, so a rerun boots the same device fresh.
Once every selected bundle has printed its end line, xcodebuild is stopped
when its log has not grown and it and its children used under 1% of a CPU for
WORKOUT_TEST_IDLE_SECONDS (300), checked every WORKOUT_TEST_IDLE_POLL_SECONDS (15). The run then says
so on stderr, keeps its lease, and exits 65 when the log names a failing test, else 0; its bundle
may be unfinished, so the counts may read `-`.
Before those end lines, xcodebuild is stopped when no test starts or finishes for
WORKOUT_TEST_STALL_SECONDS (600), however busy it is and whatever else it logs. The app under test
ends with it. The run names each test that started and never finished on stderr, keeps its lease, and
exits 79. That is a hang to debug, where 69 is a rerun. Keep the limit well above
WORKOUT_TEST_MAX_ALLOWANCE. Time the host sleeps does not count.
When a snapshot does not match its reference, scripts/snapshot-diffs.sh <bundle> lists the
reference, failure, and difference images.
The last line, on every exit after this usage text, is
  test-sim: suite=<s> passed=<n> failed=<m> expected=<k> exit=<e> load1=<start>/<end> bundle=<path>
where expected= counts tests whose only issues were known issues, which passed= leaves out, exit= is
this script's exit status, `-` means unknown, and load1 is the 1-minute load average.
Each XCTest test gets WORKOUT_TEST_ALLOWANCE seconds (60), or up to WORKOUT_TEST_MAX_ALLOWANCE (300)
when it asks for more (xcodebuild's -test-timeouts-enabled). Exits 124 when the whole test run
outlives WORKOUT_TEST_RUN_LIMIT seconds (3600), after stopping it (SIGTERM, then SIGKILL
WORKOUT_TEST_KILL_GRACE seconds (10) later), so a run that stops making
progress cannot hold its simulator for good.
A SIGALRM, such as a caller's `perl -e 'alarm N'` bound, stops the build or the run the same way,
at once, and exits 142.
A pipe such as `| tee` hides the exit status from the caller; read exit= instead.
EOF
  exit 2
}
