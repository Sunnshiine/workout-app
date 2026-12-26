#!/bin/bash
# shellcheck disable=SC2016  # stubs hold literal $
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(mktemp -d) || exit 3
root=$(cd "$root" && pwd -P)
trap 'rm -rf "$root"' EXIT
export LC_ALL=C GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=false
export PATH="$root/bin:$PATH" STUB_WATCH=$root/watch STUB_CALLER=$root/repo STUB_XCODE_SEEN=$root/xcode-seen
export WORKOUT_DISK_FLOOR=0 WORKOUT_HOST_LOCK_DIR=$root/locks
# A fake hostgate first on PATH, so no test takes or waits for a real host slot.
mkdir -p "$root/bin" && cp "$script_dir/fake-hostgate" "$root/bin/hostgate"
export FAKE_HOSTGATE_LOG=$root/hostgate.log HOSTGATE_STATE_DIR=$root/hostgate-state WORKOUT_DEV_USAGE_DIR=$root/dev-usage
unset HOSTGATE_SLOT
repo=$root/repo
pass=0
fail=0

ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
expect() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:\n%s\n    want:\n%s\n' "$2" "$3"; fi
}

mkdir -p "$root/bin" "$repo/scripts" "$repo/Sources" "$repo/App"
find "$script_dir/.." -maxdepth 1 -type f -exec cp {} "$repo/scripts/" \;

cat >"$root/bin/swift" <<'STUB'
#!/bin/bash
{ git -C "$STUB_CALLER" status --porcelain; git -C "$STUB_CALLER" rev-parse HEAD; } >>"$STUB_WATCH"
if [ "$1" = build ]; then
    broken=$(grep -rn BREAK Sources | head -1 | cut -d: -f1,2)
    [ -z "$broken" ] || { echo "error: SwiftCompile normal arm64 $PWD/${broken%:*} failed with a nonzero exit code." >&2
        echo "$PWD/$broken:5: error: cannot find 'BREAK' in scope" >&2; exit 1; }
    echo "Build complete!"
    exit 0
fi
echo "◇ Test run started."
if grep -rq FAILTEST Sources; then
    echo "✘ Test gateOpens() recorded an issue at GateTests.swift:3:5: Expectation failed: 1 == 2"
    echo "✘ Test run with 3 tests in 1 suite failed after 0.001 seconds with 1 issue."
    exit 1
fi
echo "✔ Test run with 3 tests in 1 suite passed after 0.001 seconds."
echo "	 Executed 2 tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds"
STUB
cat >"$root/bin/xcodebuild" <<'STUB'
#!/bin/bash
{ git -C "$STUB_CALLER" status --porcelain; git -C "$STUB_CALLER" rev-parse HEAD; } >>"$STUB_WATCH"
echo "$*" >>"$STUB_XCODE_SEEN"
broken=$(grep -rn XBREAK App | head -1 | cut -d: -f1,2)
[ -z "$broken" ] || { echo "$PWD/$broken:1: error: cannot find 'XBREAK' in scope"; echo "** TEST BUILD FAILED **"; exit 65; }
echo "** TEST BUILD SUCCEEDED **"
STUB
chmod +x "$root/bin/swift" "$root/bin/xcodebuild"

git init -q -b main "$repo"
git -C "$repo" config user.email t@example.com
git -C "$repo" config user.name t
printf '.build/\n' >"$repo/.gitignore"
echo 'let gate = 3' >"$repo/Sources/Gate.swift"
echo 'let app = 1' >"$repo/App/App.swift"
git -C "$repo" add -A && git -C "$repo" commit -qm base
commit() {
    echo "$2" >"$repo/$1"
    git -C "$repo" commit -qam "$3"
    git -C "$repo" rev-parse --short=8 HEAD
}
c1=$(commit Sources/Gate.swift 'let gate = 4' "raise the gate")
c2=$(commit Sources/Gate.swift 'let gate = BREAK' "break the build")
c3=$(commit Sources/Gate.swift 'let gate = 4' "repair the build")
c4=$(commit App/App.swift 'let app = XBREAK' "break App/ only")
c5=$(commit App/App.swift 'let app = 1' "repair App/")
c6=$(commit Sources/Gate.swift 'let gate = 4 // FAILTEST' "add a failing test")
echo 'let gate = BREAK' >"$repo/Sources/Gate.swift"
before=$(git -C "$repo" status --porcelain; git -C "$repo" rev-parse HEAD)

(cd "$repo" && scripts/check-each-commit.sh main~6..main) >"$root/out" 2>"$root/err"
status=$?
logs=$(sed -n '1s/^log: //p' "$root/out")
expect "every commit prints one line, a failing step names its first error and log, and the run exits 1" "$status
$(sed -E '1d; s/ [0-9]+s( |$)/ Ns\1/g' "$root/out")
$(cat "$root/err")" "1
scratch: $repo/.build/scratch/1
ok    $c1  spm-build Ns  spm-test 5 Ns  xcode-bft Ns  raise the gate
FAIL  $c2  spm-build ✘  spm-test -  xcode-bft -  break the build
      Sources/Gate.swift:1:5: error: cannot find 'BREAK' in scope
      log: $logs/$c2-spm-build.log
ok    $c3  spm-build Ns  spm-test 5 Ns  xcode-bft Ns  repair the build
FAIL  $c4  spm-build Ns  spm-test 5 Ns  xcode-bft ✘  break App/ only
      App/App.swift:1:1: error: cannot find 'XBREAK' in scope
      log: $logs/$c4-xcode-bft.log
ok    $c5  spm-build Ns  spm-test 5 Ns  xcode-bft Ns  repair App/
FAIL  $c6  spm-build Ns  spm-test ✘  xcode-bft -  add a failing test
      ✘ Test gateOpens() recorded an issue at GateTests.swift:3:5: Expectation failed: 1 == 2
      log: $logs/$c6-spm-test.log
3 of 6 commits failed
"
expect "the logs sit under the caller's .build/check-each-commit" "${logs%/*}" "$repo/.build/check-each-commit"
# shellcheck source=scripts/compile-cache.sh
. "$script_dir/../compile-cache.sh"
# shellcheck source=scripts/lean-build.sh
. "$script_dir/../lean-build.sh"
expect "xcodebuild builds for testing on a generic simulator destination, with the shared build settings" "$(sort -u "$STUB_XCODE_SEEN")" \
    "build-for-testing -project WorkoutTracker.xcodeproj -scheme WorkoutTracker -destination generic/platform=iOS Simulator -skipPackagePluginValidation -skipMacroValidation CODE_SIGNING_ALLOWED=NO ${compile_cache_settings[*]} ${lean_build_settings[*]}"
expect "the caller's HEAD and status never change while commits build" "$(sort -u "$STUB_WATCH")" "$(sort -u <<<"$before")"
expect "the caller's uncommitted edit is still there after the run" "$(git -C "$repo" status --porcelain; git -C "$repo" rev-parse HEAD)" "$before"
expect "every step that runs takes one hostgate slot, once per commit" \
    "$(sed -E 's/^label=([^ ]*) wait=[^ ]* (nested=[^ ]*) .* record ([^ ]*) ([^ ]*) -- .*/\1 \2 \3 \4/' "$FAKE_HOSTGATE_LOG" | sort | uniq -c)" \
    "   6 workout-app:check-each-commit.sh nested=no swift build
   5 workout-app:check-each-commit.sh nested=no swift test
   4 workout-app:check-each-commit.sh nested=no xcodebuild build-for-testing"

mv "$root/bin/hostgate" "$root/hostgate.off"
(cd "$repo" && PATH=$(printf '%s' "$PATH" | tr ':' '\n' | while IFS= read -r d; do [ -x "$d/hostgate" ] || printf '%s:' "$d"; done | sed 's/:$//') \
    scripts/check-each-commit.sh main~6..main~5) >"$root/out" 2>"$root/err"
status=$?
mv "$root/hostgate.off" "$root/bin/hostgate"
expect "with no hostgate every step still runs, each after the one loud line naming the install" \
    "$status $(sed -E '1,2d; s/ [0-9]+s( |$)/ Ns\1/g' "$root/out")
$(sort "$root/err" | uniq -c)" "0 ok    $c1  spm-build Ns  spm-test 5 Ns  xcode-bft Ns  raise the gate
   3 hostgate is not on PATH, so this build takes no host-wide slot and may stall every other agent; install it: gh api -H 'Accept: application/vnd.github.raw' repos/Sunnshiine/hostgate/contents/install | sh"

(cd "$repo" && scripts/check-each-commit.sh main~1) >"$root/out" 2>"$root/err"
expect "BASE alone means BASE..HEAD" "$? $(sed -E '1,2d; s/ [0-9]+s( |$)/ Ns\1/g' "$root/out")" \
    "1 FAIL  $c6  spm-build Ns  spm-test ✘  xcode-bft -  add a failing test
      ✘ Test gateOpens() recorded an issue at GateTests.swift:3:5: Expectation failed: 1 == 2
      log: $(sed -n '1s/^log: //p' "$root/out")/$c6-spm-test.log
1 of 1 commits failed"

(cd "$repo" && scripts/check-each-commit.sh main..main) >"$root/out" 2>"$root/err"
expect "an empty range exits 2" "$? $(cat "$root/out" "$root/err")" "2 no commits in main..main"

(cd "$repo" && scripts/check-each-commit.sh main~1...main) >"$root/out" 2>"$root/err"
expect "a three-dot range is a usage error" "$? $(cat "$root/out")
$(head -1 "$root/err")" "2 
A...B names both sides of a fork; check-each-commit.sh takes BASE..HEAD"

(cd "$repo" && scripts/check-each-commit.sh nope..main) >"$root/out" 2>"$root/err"
expect "a range git cannot resolve exits 2" "$? $(cat "$root/out" "$root/err")" "2 not a commit range: nope..main"

rm -f "$STUB_WATCH" "$STUB_XCODE_SEEN"
(cd "$repo" && WORKOUT_DISK_FLOOR=99999999 WORKOUT_ADMIT_WAIT=0 scripts/check-each-commit.sh main~1) >"$root/out" 2>"$root/err"
expect "free disk under WORKOUT_DISK_FLOOR on the scratch tree's volume stops the run with 75 before any build" \
    "$? $(cat "$STUB_WATCH" "$STUB_XCODE_SEEN" 2>/dev/null)$(sed -E -e 's/free disk is [0-9]+ MB/free disk is N MB/' -e 's/after [0-2] s/after N s/' "$root/err")" \
    "75 gave up after N s waiting for free disk: free disk is N MB on the volume holding $repo/.build/scratch/1, under the floor of 99999999 MB (WORKOUT_DISK_FLOOR) a build needs"

rm -f "$STUB_WATCH" "$STUB_XCODE_SEEN"
(cd "$repo" && FAKE_HOSTGATE_GIVE_UP=1 scripts/check-each-commit.sh main~1) >"$root/out" 2>"$root/err"
expect "a slot hostgate gives up on stops the run with 75, not as a failing commit" \
    "$? $(cat "$STUB_XCODE_SEEN" 2>/dev/null)" "75 "
printf '\npassed %s, failed %s\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
