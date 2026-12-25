#!/bin/bash
# scripts/crap-scorer.sh builds the CRAP scorer once per source and compiler and shares it between
# worktrees. A fake swift "builds" a signed shell script naming the source it came from, and
# fake-hostgate stands in for the slot, so no test compiles anything or takes a host slot.
set -uo pipefail
unset GITHUB_ACTIONS HOSTGATE_SLOT CRAP_SCORER_CACHE

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$(mktemp -d)" && pwd -P) || exit 3
trap 'rm -rf "$root"' EXIT
repo=$root/repo
lane=$root/lane
cache=$repo/.claude/work/crap-scorer
mkdir -p "$repo/scripts" "$repo/tools/crap/Sources/crap" "$repo/tools/crap/Tests/CRAPKitTests" "$root/bin"
cp "$script_dir/../crap-scorer.sh" "$script_dir/../build-slot.sh" "$script_dir/../sim-lock.sh" \
    "$script_dir/../dev-usage.sh" "$script_dir/../dev-usage.py" "$script_dir/../hostgate-version" "$repo/scripts/"
cp "$script_dir/fake-hostgate" "$root/bin/hostgate"
export FAKE_HOSTGATE_LOG=$root/slots WORKOUT_DEV_USAGE_DIR=$root/usage WORKOUT_DISK_FLOOR=0 WORKOUT_HOST_LOCK_DIR=$root/locks
pass=0
fail=0

ok()  { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:  %s\n    want: %s\n' "$2" "$3"; fi; }

# The scorer it builds prints the source's text. FAKE_SWIFT_SLOW=1 holds the build for a second,
# FAKE_SWIFT_FAIL=1 fails it, and FAKE_SWIFT_EDIT=FILE appends a line to FILE as the build starts.
cat >"$root/bin/swift" <<STUB
#!/bin/sh
echo "swift \$*" >>"$root/calls"
[ "\$1 \$2 \$4" = "build --package-path --scratch-path" ] || { echo "fake swift: unexpected \$*"; exit 64; }
[ -d "\$3/Tests/CRAPKitTests" ] || { echo "error: no Tests/CRAPKitTests"; exit 1; }
[ -z "\${FAKE_SWIFT_EDIT:-}" ] || echo '// edited mid-build' >>"\$FAKE_SWIFT_EDIT"
[ -z "\${FAKE_SWIFT_SLOW:-}" ] || sleep 1
[ -z "\${FAKE_SWIFT_FAIL:-}" ] || { echo "error: fake swift failed"; exit 1; }
mkdir -p "\$5/debug"
printf '#!/bin/sh\necho "%s"\n' "\$(cat "\$3/Sources/crap/main.swift")" >"\$5/debug/crap"
chmod +x "\$5/debug/crap"
codesign -f -s - "\$5/debug/crap" 2>/dev/null
STUB
printf 'a compiler\n' >"$root/swiftc"
printf '#!/bin/sh\n[ "$*" = "--find swiftc" ] && echo "%s/swiftc"\n' "$root" >"$root/bin/xcrun"
chmod +x "$root/bin/"* "$root/swiftc"

echo '// one' >"$repo/tools/crap/Sources/crap/main.swift"
echo '// manifest' >"$repo/tools/crap/Package.swift"
echo '{}' >"$repo/tools/crap/Package.resolved"
echo 'row' >"$repo/tools/crap/baseline.tsv"
echo '// test' >"$repo/tools/crap/Tests/CRAPKitTests/T.swift"
printf '.claude/\n.build/\n' >"$repo/.gitignore"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm t
git -C "$repo" worktree add -q "$lane" 2>/dev/null

reset() { rm -rf "$cache" "$root/calls" "$root/slots"; touch "$root/calls" "$root/slots"; }
scorer() { PATH="$root/bin:$PATH" "${1:-$repo}/scripts/crap-scorer.sh" "$root/build.log"; }
run() { scorer "$@" >"$root/out" 2>"$root/err"; status=$?; }
builds() { wc -l <"$root/calls" | tr -d ' '; }
cached() { find "$cache" -mindepth 1 -maxdepth 1 -name 'crap-*' 2>/dev/null; }
binaries() { cached | grep -c . | tr -d ' '; }
leftovers() { find "$cache" -maxdepth 1 -name '.build.*' 2>/dev/null | wc -l | tr -d ' '; }
says() { "$(cat "$root/out")" 2>&1; }

echo "one build serves every worktree"
reset
run "$lane"
expect "a worktree's first call builds in a slot labelled workout-app:crap.sh" \
    "$status $(builds) $(cut -d' ' -f1,3 "$root/slots")" "0 1 label=workout-app:crap.sh nested=no"
expect "into the main checkout's cache, printing that path alone" "$(cat "$root/out")|$(cat "$root/err")" "$(cached)|"
expect "the path runs, and the build tree is gone" "$(says) $(binaries) $(leftovers)" "// one 1 0"
run "$repo"
expect "another worktree's call runs no swift and takes no slot" "$status $(builds) $(grep -c . "$root/slots") $(says)" "0 1 1 // one"
expect "no worktree got a .build" "$(find "$repo/tools/crap" "$lane/tools/crap" -name .build)" ""

echo "the key is what the build reads"
want=1
for file in Sources/crap/main.swift Package.swift Package.resolved; do
    echo '// edited' >>"$repo/tools/crap/$file"
    run
    want=$((want + 1))
    expect "an edited $file misses" "$status $(builds) $(binaries)" "0 $want $want"
done
mv "$repo/tools/crap/Sources/crap/main.swift" "$repo/tools/crap/Sources/main.swift"
FAKE_SWIFT_FAIL=1 run
expect "a renamed source misses" "$status $(builds)" "1 $((want + 1))"
git -C "$repo" clean -qfd tools && git -C "$repo" checkout -q -- tools
run
expect "the original source hits its own binary again" "$status $(builds) $(says)" "0 $((want + 1)) // one"
echo 'another row' >>"$repo/tools/crap/baseline.tsv"
echo '// edited' >>"$repo/tools/crap/Tests/CRAPKitTests/T.swift"
run
expect "an edited baseline or scorer test still hits" "$status $(builds)" "0 $((want + 1))"
git -C "$repo" checkout -q -- tools
printf 'newer\n' >>"$root/swiftc"
run
expect "another compiler misses" "$status $(builds)" "0 $((want + 2))"

echo "a source it cannot hash gets no binary"
reset
mkdir "$root/no-md5"
printf '#!/bin/sh\nexit 127\n' >"$root/no-md5/md5"
chmod +x "$root/no-md5/md5"
PATH="$root/no-md5:$PATH" run
expect "a failed md5 exits nonzero, printing no path and building nothing" \
    "$((status != 0)) $(cat "$root/out")|$(builds) $(binaries)" "1 |0 0"

echo "an edit during the build cannot put the new source's binary at the old source's key"
reset
FAKE_SWIFT_EDIT=$repo/tools/crap/Sources/crap/main.swift run
expect "the call builds the source as it was" "$status $(says)" "0 // one"
run
expect "the edited source misses" "$status $(builds) $(says | tail -1)" "0 2 // edited mid-build"
git -C "$repo" checkout -q -- tools

echo "calls that miss together build once"
reset
pids=()
for i in 1 2 3 4; do
    FAKE_SWIFT_SLOW=1 scorer "$([ $((i % 2)) = 0 ] && echo "$repo" || echo "$lane")" >"$root/out-$i" 2>"$root/err-$i" &
    pids+=($!)
done
statuses=
for pid in "${pids[@]}"; do wait "$pid"; statuses="$statuses$?"; done
expect "each prints the one binary" "$statuses $(builds) $(sort -u "$root"/out-?)" "0000 1 $(cached)"
expect "and three said they waited" "$(cat "$root"/err-? | grep -c 'waiting for another build')" 3

echo "a cached binary that would not run is built again"
reset
run
bin=$(cached)
echo 'echo "a stranger wrote this"' >>"$bin"
run
expect "an edited copy is replaced" "$status $(builds) $(says)" "0 2 // one"
mkdir -p "$cache/.build.killed/scratch"
rm -f "$bin"
run
expect "a miss sweeps the build tree a killed run left" "$status $(leftovers)" "0 0"

echo "a build that does not happen caches nothing"
reset
FAKE_SWIFT_FAIL=1 run
expect "a failed build exits 1 with its log and no path" "$status $(cat "$root/out")|$(cat "$root/err")|$(binaries) $(leftovers)" \
    "1 |error: fake swift failed|0 0"
FAKE_HOSTGATE_GIVE_UP=1 run
expect "a slot that never came free exits 75 with no path" "$status $(cat "$root/out")|$(builds) $(binaries) $(leftovers)" "75 |1 0 0"
run
expect "and the next call builds" "$status $(builds) $(says)" "0 2 // one"

echo "CI, and a cache it cannot use, build in place"
reset
GITHUB_ACTIONS=true run
expect "CI builds in tools/crap/.build, which ci.yml caches, and says nothing" \
    "$status $(cat "$root/out")|$(cat "$root/err")|$(cat "$root/calls")|$(binaries)" \
    "0 $repo/tools/crap/.build/debug/crap||swift build --package-path $repo/tools/crap --scratch-path $repo/tools/crap/.build|0"
echo 'a file' >"$root/not-a-dir"
CRAP_SCORER_CACHE=$root/not-a-dir run
expect "an unwritable cache builds in place, naming why" "$status $(cat "$root/out")|$(cat "$root/err")" \
    "0 $repo/tools/crap/.build/debug/crap|crap-scorer.sh: cannot write the scorer cache at $root/not-a-dir, so this worktree builds its own scorer"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
