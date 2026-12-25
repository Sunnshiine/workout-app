#!/bin/bash
set -uo pipefail

usage() {
    cat <<'EOF'
usage: scripts/run-script-tests.sh

Runs every *.test.sh and *-test.sh under scripts/, SCRIPT_TESTS_JOBS (4) at a time, then, one at a
time, each file with a line starting "# script-tests: serial". Mark a file that way when a busy
machine could flip one of its checks, as one that measures CPU or a wall time can be. Every other
test must share no fixed path, port or lock with another.

Prints each file's output whole, in a GitHub log group, as the file finishes. Exits 1 when a test
fails or never reports a status, or when there is no test.
EOF
}

# run_one WORK TEST: the output goes to a file, not a pipe, which a process the test leaves behind would
# hold open. lockf keeps two tests' groups from interleaving.
run_one() {
    local work=$1 test=$2 name=${2//\//_} status=0 began=$SECONDS
    lockf -k "$work/print.lock" echo "started $test"
    "$test" >"$work/$name.log" 2>&1 </dev/null || status=$?
    {
        echo "::group::$test"
        cat "$work/$name.log"
        [ "$status" = 0 ] || echo "::error::$test failed"
        echo "::endgroup::"
        echo "finished $test: exit $status after $((SECONDS - began)) s"
    } >"$work/$name.group"
    lockf -k "$work/print.lock" cat "$work/$name.group"
    echo "$status" >"$work/$name.status"
}

case ${1:-} in
    --one) run_one "$2" "$3"; exit 0 ;;
    -h | --help) usage; exit 0 ;;
    ?*) usage >&2; exit 2 ;;
esac

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
jobs=${SCRIPT_TESTS_JOBS:-4}
case $jobs in '' | *[!0-9]* | 0*) echo "SCRIPT_TESTS_JOBS must be a whole number of at least 1: $jobs" >&2; exit 2 ;; esac

tests=$(find scripts \( -name '*.test.sh' -o -name '*-test.sh' \) | sort)
if [ -z "$tests" ]; then
    echo "::error::found no script test under scripts/"
    exit 1
fi
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

parallel='' serial=''
for test in $tests; do
    if grep -q '^# script-tests: serial' "$test"; then serial+="$test"$'\n'; else parallel+="$test"$'\n'; fi
done

# Two tests run the pinned SwiftLint, and on a cold cache both would download it to the same path. A
# failure here is theirs to report.
scripts/lint.sh --print-path >/dev/null || true

printf %s "$parallel" | xargs -n 1 -P "$jobs" scripts/run-script-tests.sh --one "$work"
for test in $serial; do
    scripts/run-script-tests.sh --one "$work" "$test"
done

count=0 failed=0
for test in $tests; do
    count=$((count + 1))
    status=$(cat "$work/${test//\//_}.status" 2>/dev/null)
    [ "$status" != 0 ] || continue
    failed=$((failed + 1))
    [ -n "$status" ] || echo "::error::$test never reported a status"
    echo "failed: $test"
done
echo "$count script tests, $failed failed"
[ "$failed" = 0 ]
