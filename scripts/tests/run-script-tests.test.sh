#!/bin/bash
set -uo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(mktemp -d) || exit 3
trap 'rm -rf "$root"' EXIT
repo=$root/repo
export EVENTS=$root/events
pass=0
fail=0

ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:\n%s\n    want:\n%s\n' "$2" "$3"; fi; }

fresh() {
    rm -rf "$repo" "$EVENTS"
    mkdir -p "$repo/scripts/tests"
    : >"$EVENTS"
    cp "$script_dir/../run-script-tests.sh" "$repo/scripts/"
    printf '#!/bin/sh\necho "lint $*" >>"$EVENTS"\n' >"$repo/scripts/lint.sh"
    chmod +x "$repo/scripts/lint.sh"
}
# add NAME BODY: a test at scripts/NAME that runs BODY.
add() { printf '#!/bin/bash\n%s\n' "$2" >"$repo/scripts/$1"; chmod +x "$repo/scripts/$1"; }
run() { "$repo/scripts/run-script-tests.sh" >"$root/out" 2>"$root/err"; status=$?; }
group() { awk -v head="::group::$1" '$0 == head { on = 1 } on { print } $0 == "::endgroup::" { on = 0 }' "$root/out"; }
last() { tail -1 "$root/out"; }

# Each of the pair waits for the other to start, so they pass only when they run at the same time.
meet='touch "$EVENTS.$0.up"; for _ in $(seq 100); do [ -e "$EVENTS.$other.up" ] && break; sleep 0.1; done; [ -e "$EVENTS.$other.up" ]'
meet=${meet//\$0/\$me}

fresh
add tests/a.test.sh "me=a other=b; $meet || exit 1; echo 'a out'; echo 'a err' >&2; echo a >>\"\$EVENTS\""
add tests/b.test.sh "me=b other=a; $meet || exit 1; sleep 0.5; echo b >>\"\$EVENTS\""
add c-test.sh $'# script-tests: serial, a reason\necho c >>"$EVENTS"'
add tests/helper.sh 'echo helper >>"$EVENTS"'
run
expect "two tests run at once, then the serial one alone, and a helper never" \
    "$status $(tr '\n' ' ' <"$EVENTS")" "0 lint --print-path a b c "
expect "a test's output and errors print in one group" "$(group scripts/tests/a.test.sh)" \
    $'::group::scripts/tests/a.test.sh\na out\na err\n::endgroup::'
expect "the last line counts the tests" "$(last)" "3 script tests, 0 failed"

for kind in parallel serial; do
    fresh
    mark=''
    [ "$kind" = parallel ] || mark=$'# script-tests: serial\n'
    add tests/a.test.sh "${mark}echo 'why it broke'; exit 255"
    add tests/b.test.sh 'echo b >>"$EVENTS"'
    add tests/c.test.sh $'# script-tests: serial\necho c >>"$EVENTS"'
    SCRIPT_TESTS_JOBS=1 run
    expect "a failing $kind test fails the run, and the rest still run" \
        "$status $(tr '\n' ' ' <"$EVENTS") $(last)" "1 lint --print-path b c  3 script tests, 1 failed"
    expect "a failing $kind test's group holds its output and an error naming it" "$(group scripts/tests/a.test.sh)" \
        $'::group::scripts/tests/a.test.sh\nwhy it broke\n::error::scripts/tests/a.test.sh failed\n::endgroup::'
done

fresh
mkdir -p "$repo/scripts/a"
add a/b.test.sh 'echo "a/b out"; exit 1'
add a_b.test.sh 'sleep 0.5; echo "a_b out"'
run
expect "a/b and a_b keep their own output and status" \
    "$status $(grep '^failed: ' "$root/out") $(last) $(group scripts/a/b.test.sh | sed -n 2p) $(group scripts/a_b.test.sh | sed -n 2p)" \
    "1 failed: scripts/a/b.test.sh 2 script tests, 1 failed a/b out a_b out"

fresh
add tests/a.test.sh 'kill -KILL $PPID'
add tests/b.test.sh 'exit 0'
run
expect "a test whose runner dies before it reports counts as failed" \
    "$status $(grep -c '^::error::scripts/tests/a.test.sh never reported a status$' "$root/out")" "1 1"

fresh
add tests/a.test.sh 'exit 0'
chmod -x "$repo/scripts/tests/a.test.sh"
run
expect "a test that cannot be run fails" "$status $(last)" "1 1 script tests, 1 failed"

fresh
run
expect "no test at all fails" "$status $(cat "$root/out")" "1 ::error::found no script test under scripts/"

SCRIPT_TESTS_JOBS=0 run
expect "SCRIPT_TESTS_JOBS under 1 exits 2" "$status $(cat "$root/err")" "2 SCRIPT_TESTS_JOBS must be a whole number of at least 1: 0"

printf '\npassed %d, failed %d\n' "$pass" "$fail"
[ "$fail" = 0 ]
