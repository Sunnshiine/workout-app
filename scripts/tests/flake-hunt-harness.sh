# shellcheck shell=bash
# CI sets GITHUB_ACTIONS, under which test-log-summary.sh adds ::error lines these checks do not expect.
unset GITHUB_ACTIONS

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(mktemp -d) || exit 3
# Every process a hunt here starts runs a stub under $root/bin, so this ends exactly the harness's own.
trap 'pkill -f "$root/" 2>/dev/null; rm -rf "$root"' EXIT
repo=$root/repo
mkdir -p "$repo/scripts" "$root/bin"
find "$script_dir/.." -maxdepth 1 -type f -exec cp {} "$repo/scripts/" \;
export WORKOUT_DISK_FLOOR=0 WORKOUT_HOST_LOCK_DIR=$root/locks
# A fake hostgate first on PATH, so no test takes or waits for a real host slot.
mkdir -p "$root/bin" && cp "$script_dir/fake-hostgate" "$root/bin/hostgate"
export FAKE_HOSTGATE_LOG=$root/hostgate.log HOSTGATE_STATE_DIR=$root/hostgate-state WORKOUT_DEV_USAGE_DIR=$root/dev-usage
unset HOSTGATE_SLOT
pass=0
fail=0

ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
# What the last hunt printed to stderr. About one hunt in a hundred, bash adds a harmless "child setpgid"
# line, when a job is quicker to exec than bash is to give it its process group.
said() { grep -v ': child setpgid (.*): Operation not permitted$' "$root/err"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }

cat >"$root/bin/swift" <<'STUB'
#!/bin/sh
[ "$1" = test ] || { [ -z "${STUB_BUILD_HOLD:-}" ] || { echo $$ >"$STUB_BUILD_HOLD"; exec "${0%/*}/spin"; }; [ -z "${STUB_BUILD_LOG:-}" ] || cat "$STUB_BUILD_LOG"; exit "${STUB_BUILD_RC:-0}"; }
while [ $# -gt 0 ]; do [ "$1" = --xunit-output ] && xunit=$2; shift; done
[ -z "${STUB_HOLD:-}" ] || { "${0%/*}/spin" </dev/null >/dev/null 2>&1 & echo $! >"$STUB_HOLD"; while :; do sleep 0.1; done; }
[ -z "${STUB_TESTS:-}" ] ||
    printf '<testsuites>\n  <testsuite name="TestResults" errors="0" tests="%s" failures="0">\n' "$STUB_TESTS" \
        >"${xunit%.xml}-swift-testing.xml"
cat "$STUB_LOG"
exit "$STUB_RC"
STUB
printf '#!/bin/sh\nexit 1\n' >"$root/bin/gh"
printf '#!/bin/sh\nwhile :; do sleep 0.2; done\n' >"$root/bin/spin"
ln -s spin "$root/bin/yes"
chmod +x "$root/bin/swift" "$root/bin/gh" "$root/bin/spin"

loops() { pgrep -f "$root/bin/yes" | wc -l | tr -d ' '; }
loops_settled() { local i=0; while [ "$(loops)" != 0 ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done; loops; }

alive() { local pid n=0; for pid in "$@"; do ! kill -0 "$pid" 2>/dev/null || n=$((n + 1)); done; echo "$n"; }
settled() { local i=0; while [ "$(alive "$@")" != 0 ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done; alive "$@"; }
export WORKOUT_RUN_DIR=$root/runs
printf 'x\n' >"$root/swift.log"
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'; stderr: $(cat "$root/err")"; fi; }
