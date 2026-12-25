#!/bin/bash
set -uo pipefail

awk_file=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/test-log.awk
pass=0
fail=0

check() {
    local mode=$1 name=$2 log=$3 want=$4 got
    got=$(printf '%s\n' "$log" | awk -v mode="$mode" -v root=/slot/ -f "$awk_file" 2>&1)
    if [ "$got" = "$want" ]; then
        pass=$((pass + 1))
        printf '  ok   %s\n' "$name"
    else
        fail=$((fail + 1))
        printf '  FAIL %s\n    got:\n%s\n    want:\n%s\n' "$name" "$got" "$want"
    fi
}

check failures "a swift test log with twelve failures among passing tests names all twelve" \
"[1/1] Planning build
Test Suite 'All tests' started at 2026-10-12 11:00:00.000.
Test Case '-[WorkoutTrackerTests.SyncTests testFlushKeepsOrder]' started.
Test Case '-[WorkoutTrackerTests.SyncTests testFlushKeepsOrder]' passed (0.002 seconds).
Test Case '-[WorkoutTrackerTests.SyncTests testFlushDropsNothing]' started.
/repo/Tests/Unit/SyncTests.swift:12: error: -[WorkoutTrackerTests.SyncTests testFlushDropsNothing] : XCTAssertEqual failed: (\"1\") is not equal to (\"2\")
Test Case '-[WorkoutTrackerTests.SyncTests testFlushDropsNothing]' failed (0.003 seconds).
Test Case '-[WorkoutTrackerTests.SyncTests testRetryAfterFailure]' failed (0.001 seconds).
Test Suite 'All tests' failed at 2026-10-12 11:00:00.010.
	 Executed 3 tests, with 2 failures (0 unexpected) in 0.006 (0.010) seconds
◇ Test run started.
↳ Testing Library Version: 2084
◇ Test canMoveOnIsFalseOnLastSession() started.
✔ Test canMoveOnIsFalseOnLastSession() passed after 0.010 seconds.
✘ Test \"Every cell of the RPE Table matches the published RTS chart\" recorded an issue with 1 argument reps → 3 at RPETableTests.swift:9:9: Expectation failed: 1 == 2
✘ Test \"Every cell of the RPE Table matches the published RTS chart\" with 12 test cases failed after 0.004 seconds with 3 issues.
✘ Test suggestsLoadForRPESet() failed after 0.013 seconds with 1 issue.
✘ Test grows(n:) with 1 test case failed after 0.001 seconds with 1 issue.
✔ Test grows(m:) passed after 0.001 seconds.
━ Test replanningKeepsTheLandedWrite() recorded a known issue at SyncCoordinatorReplanTests.swift:693:9: Expectation failed
✔ Test replanningKeepsTheLandedWrite() passed after 0.002 seconds with 1 known issue.
✘ Test failedSetIsRetried() failed after 0.002 seconds with 1 issue.
✘ Test ordering() recorded an issue at A.swift:1:1: Expectation failed: done failed after start
✘ Test ordering() failed after 0.001 seconds with 1 issue.
"$'\e[91m✘\e[0m'" Test coloredFailure() failed after 0.100 seconds with 1 issue.
✘ Test \"Load Basis line names its Set Log\" failed after 0.001 seconds with 2 issues.
✘ Test sheetRowParses(row:) with 4 test cases failed after 0.003 seconds with 4 issues.
✘ Test cliPrintsJSON() failed after 0.004 seconds with 1 issue.
✘ Test exportWritesCSV() failed after 0.002 seconds with 1 issue.
✘ Suite RPETableTests failed after 0.005 seconds with 3 issues.
✘ Test run with 1020 tests in 11 suites failed after 2.921 seconds with 12 issues (including 1 known issue)." \
"\"Every cell of the RPE Table matches the published RTS chart\"
\"Load Basis line names its Set Log\"
SyncTests.testFlushDropsNothing
SyncTests.testRetryAfterFailure
cliPrintsJSON
coloredFailure
exportWritesCSV
failedSetIsRetried
grows(n:)
ordering
sheetRowParses(row:)
suggestsLoadForRPESet"

check failures "an xcodebuild log names each failing test once, qualified by its suite" \
"◇ Test run started.
✘ Test someTest(height:setCount:) with 2 test cases failed after 0.010 seconds with 2 issues.
✘ Test failsOnPurpose() failed after 0.001 seconds with 1 issue.
✔ Test passes() passed after 0.001 seconds.
Test Case '-[WorkoutTrackerUITests.WorkoutTrackerUISmokeTests testMoveOnAdvancesToNextExercise]' failed (9.120 seconds).
Test Case '-[WorkoutTrackerUITests.WorkoutTrackerUISmokeTests testLaunches]' passed (3.001 seconds).
Test Case '-[WorkoutTrackerTests.LegacyTests testOld]' failed (0.100 seconds).
Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.
✘ Test run with 1021 tests in 12 suites failed after 2.172 seconds with 3 issues.

Failing tests:
	-[SomeSuite someTest(height:setCount:)]
	Issue769FailingProbeTests.failsOnPurpose()
	PlainSuite.plainTest()
	WorkoutTrackerUISmokeTests.testMoveOnAdvancesToNextExercise()
	AtmosphereVisualTests.livingPaperMatchesVisualBaseline()

** TEST EXECUTE FAILED **" \
"AtmosphereVisualTests.livingPaperMatchesVisualBaseline
Issue769FailingProbeTests.failsOnPurpose
LegacyTests.testOld
PlainSuite.plainTest
SomeSuite.someTest(height:setCount:)
WorkoutTrackerUISmokeTests.testMoveOnAdvancesToNextExercise"

passing="◇ Test run started.
◇ Test a() started.
◇ Test grows(n:) started.
✔ Test grows(n:) with 2 test cases passed after 0.001 seconds.
➜ Test b() skipped: \"off\"
◇ Test a() started.
✔ Test a() passed after 0.001 seconds with 1 known issue.
✔ Test run with 1020 tests in 11 suites passed after 2.921 seconds.
Test Case '-[M.C testA]' started.
Test Case '-[M.C testA]' passed (0.001 seconds).
	 Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds"
check failures "a passing log names nothing" "$passing" ""
check count "count adds Swift Testing's run line to XCTest's Executed line" "$passing" 1021
check count "a log with no run line counts 0" "Build complete!" 0

check failures "a crash names the one test that started and never finished" \
"Test Case '-[M.C testA]' started.
Test Case '-[M.C testA]' passed (0.001 seconds).
◇ Test run started.
◇ Test grows(n:) started.
◇ Test \"Load Basis line names its Set Log\" started.
✘ Test \"Load Basis line names its Set Log\" failed after 0.001 seconds with 1 issue.
◇ Test rpeLookupStaysInTable() started.
✔ Test grows(n:) with 3 test cases passed after 0.001 seconds.
error: Process '/x/swiftpm-testing-helper --test-bundle-path /x/T.xctest' exited with unexpected signal code 5" \
"\"Load Basis line names its Set Log\"
rpeLookupStaysInTable (crashed)"
check failures "an XCTest crash names the test case that never finished" \
"Test Case '-[M.C testA]' started.
Test Case '-[M.C testA]' passed (0.001 seconds).
Test Case '-[M.C testB]' started." \
"C.testB (crashed)"
check failures "a crash with several tests running names none of them" \
"◇ Test run started.
◇ Test a() started.
◇ Test b() started.
error: Process 'helper' exited with unexpected signal code 5" \
"(test process crashed)"
check failures "a Swift Testing run that ends passing names no crash for a start line it never finished" \
"◇ Test run started.
◇ Test restPildge() started.
◇ Test restPillUrgencyCueStaysQuietBeforeFinalFiveSeconds() started.
✔ Test restPillUrgencyCueStaysQuietBeforeFinalFiveSeconds() passed after 0.112 seconds.
✔ Test run with 1081 tests in 11 suites passed after 5.683 seconds with 1 known issue." \
""
check failures "a Swift Testing run that ends failing still names a test it never finished" \
"◇ Test run started.
◇ Test a() started.
✘ Test run with 2 tests in 1 suite failed after 0.002 seconds with 1 issue." \
"a (crashed)"
check failures "a crash outside any test names the process" \
"◇ Test run started.
error: Process 'helper' exited with unexpected signal code 11" \
"(test process crashed)"

zwsp=$'\xe2\x80\x8b'
in_flight="◇ Test run started.
◇ Test finishes() started.
◇ Test hangs() started.
◇ Test repeats() started.
◇ Test repeats() started (repetition 2).
◇ Test \"Load Basis line names its Set Log\" started.
◇ Test grows(n:) started.
${zwsp}◇ Test case passing 1 argument n → 1 to grows(n:) started.
${zwsp}◇ Test case passing 1 argument line → \"Pause
full lockout\" to grows(n:) started.
${zwsp}✔ Test grows(n:) with 2 test cases passed after 0.001 seconds.
✘ Test finishes() recorded an issue at A.swift:1:1: Expectation failed: done failed after start
✘ Test finishes() failed after 0.001 seconds with 1 issue.
➜ Test off() skipped: \"off\"
[Sync] Done, outcome: clear
Test Case '-[M.C testA]' started.
Test Case '-[M.C testA]' passed (0.001 seconds).
Test Case '-[M.C testB]' started."
check unfinished "unfinished names each test in flight as the log does, a repeated and a display-named one included" "$in_flight" \
"\"Load Basis line names its Set Log\"
-[M.C testB]
hangs()
repeats()"
check events "events counts each test start, case start, finish and skip, and no other line" "$in_flight" 14
check unfinished "a passing log has no unfinished test" "$passing" ""
check events "a log with no test counts 0 events" "Testing started" 0

check first-error "first-error skips SwiftPM's SwiftCompile line for the compiler's own, without the root" \
"[3/9] Compiling WorkoutTracker A.swift
error: SwiftCompile normal arm64 /slot/Sources/A.swift failed with a nonzero exit code
/slot/Sources/A.swift:12:5: error: cannot find 'BREAK' in scope
/slot/Sources/B.swift:3:1: error: second" \
"Sources/A.swift:12:5: error: cannot find 'BREAK' in scope"
check first-error "first-error reads the driver's parse error as file:line:col: error:" \
"error: /slot/Sources/A.swift:82:8 expected ')' in expression list
error: SwiftDriver WorkoutTracker normal arm64 com.apple.xcode.tools.swift.compiler failed with a nonzero exit code.
error: Build failed" \
"Sources/A.swift:82:8: error: expected ')' in expression list"
check first-error "first-error names a test's recorded issue" \
"◇ Test run started.
✘ Test gateOpens() recorded an issue at GateTests.swift:3:5: Expectation failed: 1 == 2
error: 1 test failed" \
"✘ Test gateOpens() recorded an issue at GateTests.swift:3:5: Expectation failed: 1 == 2"
check first-error "first-error falls back to the first error: line" \
"Fetching packages
error: no space left on device
error: later" \
"error: no space left on device"
check first-error "first-error falls back to the last line" \
"one
** TEST BUILD FAILED **" \
"** TEST BUILD FAILED **"
check nonsense "an unknown mode is a usage error" "" "usage: awk -v mode=failures|unfinished|events|count|first-error [-v root=DIR/] -f test-log.awk LOG"

printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
