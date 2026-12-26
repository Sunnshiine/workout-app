#!/usr/bin/env bash
set -uo pipefail

# shellcheck source=scripts/tests/test-sim-harness.sh
. "$(dirname "${BASH_SOURCE[0]}")/test-sim-harness.sh"

printf '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\n** TEST EXECUTE SUCCEEDED **\n' >"$root/xcodebuild.log"
STUB_LOG=$root/xcodebuild.log STUB_RC=0 STUB_OUT=$root/out STUB_SEEN=$root/seen HOME=$root/home PATH="$root/bin:$PATH" \
    "$repo/scripts/test-sim.sh" --sim "$sim" unit >"$root/out" 2>"$root/err" || cat "$root/err"
got=$(grep -E '^[A-Z][A-Za-z_]*=' "$STUB_ARGS.build" | grep -vE '^(COMPILATION_CACHE|(SWIFT|CLANG)_.*PREFIX|WORKOUT_COMPILE_CACHE_)')
# shellcheck disable=SC2016  # Xcode, not the shell, expands the $(...) macros per target
want='CODE_SIGNING_ALLOWED=NO
COMPILER_INDEX_STORE_ENABLE=$(WORKOUT_INDEX_STORE_$(PROJECT_NAME:c99extidentifier):default=Default)
WORKOUT_INDEX_STORE_WorkoutTracker=NO
OTHER_SWIFT_FLAGS=$(inherited) $(WORKOUT_SWIFT_FLAGS_$(TARGET_NAME:c99extidentifier))
WORKOUT_SWIFT_FLAGS_WorkoutTrackerTests=-driver-batch-count 6'
name="a build skips the project targets' index store and batches WorkoutTrackerTests in 6 jobs, with macros left for Xcode to expand"
if [ "$got" = "$want" ]; then ok "$name"; else bad "$name"; printf '    got:\n%s\n    want:\n%s\n' "$got" "$want"; fi

printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
