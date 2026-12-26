#!/usr/bin/env bash
# shellcheck disable=SC2016  # Xcode, not the shell, expands the $(...) macros per target
set -uo pipefail

# shellcheck source=scripts/tests/test-sim-harness.sh
. "$(dirname "${BASH_SOURCE[0]}")/test-sim-harness.sh"

build_settings() {
    rm -f "$STUB_ARGS.build"
    printf '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.\n** TEST EXECUTE SUCCEEDED **\n' >"$root/xcodebuild.log"
    STUB_LOG=$root/xcodebuild.log STUB_RC=0 STUB_OUT=$root/out STUB_SEEN=$root/seen HOME=$root/home PATH="$root/bin:$PATH" \
        "$repo/scripts/test-sim.sh" --sim "$sim" unit >"$root/out" 2>"$root/err" || { echo "test-sim.sh failed: $(cat "$root/err")"; return; }
    grep -E '^[A-Z][A-Za-z_]*=' "$STUB_ARGS.build" | grep -vE '^(COMPILER_INDEX_STORE_ENABLE|OTHER_SWIFT_FLAGS|WORKOUT_(INDEX_STORE|SWIFT_FLAGS)_)' | sort
}
want=$(sort <<WANT
CODE_SIGNING_ALLOWED=NO
COMPILATION_CACHE_ENABLE_CACHING=\$(WORKOUT_COMPILE_CACHE_\$(PROJECT_NAME:c99extidentifier):default=YES)
WORKOUT_COMPILE_CACHE_WorkoutTracker=NO
COMPILATION_CACHE_CAS_PATH=$root/home/Library/Developer/Xcode/DerivedData/WorkoutTracker.CompilationCache.noindex
COMPILATION_CACHE_LIMIT_SIZE=2G
COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES
SWIFT_ENABLE_PREFIX_MAPPING=YES
CLANG_ENABLE_PREFIX_MAPPING=YES
SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES
CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES
SWIFT_OTHER_PREFIX_MAPPINGS=\$(WORKSPACE_DIR:dir:standardizepath)=/^wt \$(OBJROOT:dir:standardizepath:dir:standardizepath)=/^dd
CLANG_OTHER_PREFIX_MAPPINGS=\$(WORKSPACE_DIR:dir:standardizepath)=/^wt \$(OBJROOT:dir:standardizepath:dir:standardizepath)=/^dd
WANT
)
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:\n%s\n    want:\n%s\n' "$2" "$3"; fi; }

expect "a build puts package targets on the repo's own compilation cache, with macros left for Xcode to expand" "$(build_settings)" "$want"
expect "WORKOUT_COMPILE_CACHE=0 builds with none of the cache settings" "$(WORKOUT_COMPILE_CACHE=0 build_settings)" "CODE_SIGNING_ALLOWED=NO"

printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
