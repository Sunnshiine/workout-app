#!/usr/bin/env bash
# The DerivedData and --legacy-sims passes of prune-merged-worktrees.sh, over fake folders under a
# fake HOME and a fake xcrun, so --apply reaches neither the real DerivedData nor a real simulator.
set -uo pipefail

# shellcheck source=scripts/tests/prune-merged-worktrees-harness.sh
. "$(dirname "${BASH_SOURCE[0]}")/prune-merged-worktrees-harness.sh"

expect() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '    got:\n%s\n    want:\n%s\n' "$2" "$3"; fi
}
repo="$root/repo"
wt="$root/wt"
dd="$HOME/Library/Developer/Xcode/DerivedData"
mkdir -p "$root/bin" "$wt" "$dd"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
git -C "$root" init -q --bare origin.git
git init -q -b main "$repo"
git -C "$repo" remote add origin "$root/origin.git"
mkdir "$repo/WorkoutTracker.xcodeproj"
touch "$repo/WorkoutTracker.xcodeproj/project.pbxproj"
git -C "$repo" add -A
git -C "$repo" commit -qm base
for b in live merged raced; do
    git -C "$repo" worktree add -q -b "$b" "$wt/$b" main
    git -C "$wt/$b" commit -q --allow-empty -m "$b"
    git -C "$wt/$b" push -q -u origin "$b"
done
jq -n --arg m "$(git -C "$repo" rev-parse merged)" --arg r "$(git -C "$repo" rev-parse raced)" \
    '[{number:1,state:"MERGED",headRefName:"merged",headRefOid:$m},{number:2,state:"MERGED",headRefName:"raced",headRefOid:$r}]' \
    >"$root/prs.json"
printf '#!/bin/sh\ncat "%s/prs.json"\n' "$root" >"$root/bin/gh"
cat >"$root/bin/git" <<'WRAP'
#!/usr/bin/env bash
# Dirties the raced worktree at the first removal, after the scan judged it clean.
[ "${1:-} ${2:-}" != "worktree remove" ] || touch "$RACED/new.txt"
exec "$REAL_GIT" "$@"
WRAP
REAL_GIT=$(command -v git)
export REAL_GIT RACED="$wt/raced"

folder() {
    mkdir -p "$dd/$1/Build"
    echo built >"$dd/$1/Build/product"
    [ -z "${2:-}" ] || python3 -c 'import plistlib, sys
plistlib.dump({"WorkspacePath": sys.argv[2]}, open(sys.argv[1] + "/info.plist", "wb"))' "$dd/$1" "$2"
}
folder WorkoutTracker-gone "$wt/gone/WorkoutTracker.xcodeproj"
folder WorkoutTracker-scratch "$repo/.build/scratch/7/WorkoutTracker.xcodeproj"
folder WorkoutTracker-live "$wt/live/WorkoutTracker.xcodeproj"
folder WorkoutTracker-merged "$wt/merged/WorkoutTracker.xcodeproj"
folder WorkoutTracker-raced "$wt/raced/WorkoutTracker.xcodeproj"
folder WorkoutTracker-unmounted "$root/volume/checkouts/a/WorkoutTracker.xcodeproj"
mkdir -p "$root/elsewhere" "$repo/.build/scratch"
folder WorkoutTracker-stranger "$root/elsewhere/gone/WorkoutTracker.xcodeproj"
folder WorkoutTracker-workspace "$wt/gone/Other.xcworkspace"
folder WorkoutTracker-noplist
folder OtherApp-gone "$wt/gone/WorkoutTracker.xcodeproj"

cat >"$root/bin/xcrun" <<STUB
#!/bin/sh
echo "\$*" >>"$root/sim-calls"
case "\$1 \$2" in
    "simctl list") cat "$root/devices.json" ;;
    "simctl delete") ;;
    *) exit 64 ;;
esac
STUB
chmod +x "$root/bin/"*
export PATH="$root/bin:$PATH"
devices() {
    python3 - "$root" "$1" <<'PY'
import datetime, json, os, plistlib, sys
root, raced = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc)
def device(udid, name, days=60, state="Shutdown", apps=()):
    data = f"{root}/sims/{udid}/data"
    for n, app in enumerate(apps):
        folder = f"{data}/Containers/Bundle/Application/{n}/A.app"
        os.makedirs(folder, exist_ok=True)
        plistlib.dump({"CFBundleIdentifier": app}, open(folder + "/Info.plist", "wb"))
    d = {"udid": udid, "name": name, "state": state, "dataPath": data, "dataPathSize": 2 << 30}
    if days is not None: d["lastUsedAt"] = (now - datetime.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return d
ours = "com.sunnypatel.WorkoutTracker"
json.dump({"devices": {"iOS-27": [
    device("U-LANE", "workout-lane-a"),
    device("U-RACED", "workout-lane-raced", state="Booted" if raced == "raced" else "Shutdown"),
    device("U-TEMPLATE", "workout-template-v1"),
    device("U-HAND", "sheet-tab-lane", apps=[ours, ours + "UITests.xctrunner"]),
    device("U-HAND2", "sheet-tab-lane", apps=[ours, "com.other.App"]),
    device("U-HAND3", "sheet-tab-lane"),
    device("U-BOOTED", "workout-lane-booted", state="Booted"),
    device("U-RECENT", "workout-lane-recent", days=29),
    device("U-NEVER", "workout-lane-never", days=None),
    device("U-STOCK", "iPhone 17 Pro", apps=[ours]),
    device("U-LEASE", "simlock-0b", apps=[ours]),
    device("U-OTHER", "my-workout-lane-a"),
]}}, open(root + "/devices.json", "w"))
PY
}
devices calm

section() { awk -v s="$1" '$0 == s { f = 1; next } /^[A-Z]+$/ { f = 0 } f && NF' "$root/out.txt"; }

"$prune" --repo "$repo" >"$root/out.txt" 2>"$root/err.txt"
expect "a dry run exits 0 and says nothing on stderr" "$? $(cat "$root/err.txt")" "0 "
expect "it lists the DerivedData of gone and candidate checkouts and counts what it keeps" \
    "$(section DERIVEDDATA | awk '/WorkoutTracker-/ { print $NF; next } /kept/')" \
"WorkoutTracker-gone
WorkoutTracker-merged
WorkoutTracker-raced
WorkoutTracker-scratch
  kept 1: in use
  kept 1: no readable info.plist
  kept 1: unproven: $root/volume/checkouts is missing too
  kept 1: unproven: no worktree of this repository is beside it
  kept 1: unproven: not this project's workspace"
expect "without --legacy-sims it neither lists simulators nor calls xcrun" \
    "$(section SIMULATORS)$(cat "$root/sim-calls" 2>/dev/null)" ""

"$prune" --repo "$repo" --legacy-sims >"$root/out.txt" 2>&1
expect "--legacy-sims removes only idle Shutdown simulators this repo provably made" \
    "$(section SIMULATORS | awk 'NR > 1 { print $1, $NF }')" \
"remove U-LANE
remove U-RACED
remove U-TEMPLATE
remove U-HAND
keep U-HAND2
keep U-HAND3
keep U-BOOTED
keep U-RECENT
keep U-NEVER"
expect "dry runs delete nothing" \
    "$(find "$dd" -name product | grep -c .) $(sort -u "$root/sim-calls")" "10 simctl list devices -j"

# The scan reads the calm list. The re-check before each delete reads one where a run has booted U-RACED.
cat >>"$root/bin/xcrun" <<STUB
[ ! -e "$root/raced.json" ] || { [ "\$2" != list ] || mv "$root/raced.json" "$root/devices.json"; }
STUB
cp "$root/devices.json" "$root/calm.json"
devices raced
mv "$root/devices.json" "$root/raced.json"
cp "$root/calm.json" "$root/devices.json"
: >"$root/sim-calls"
"$prune" --repo "$repo" --no-size --legacy-sims --apply >"$root/out.txt" 2>&1
expect "--apply exits 1 when something listed was skipped" "$?" 1
expect "--apply removes the listed DerivedData, a removed worktree's included, and keeps a skipped worktree's" \
    "$(cd "$dd" && printf '%s\n' *)" \
"OtherApp-gone
WorkoutTracker-live
WorkoutTracker-noplist
WorkoutTracker-raced
WorkoutTracker-stranger
WorkoutTracker-unmounted
WorkoutTracker-workspace"
expect "--apply deletes the listed simulators by UDID, but not one booted since the scan" \
    "$(grep delete "$root/sim-calls")" \
"simctl delete U-LANE
simctl delete U-TEMPLATE
simctl delete U-HAND"
expect "it says why it left that one" "$(grep -c 'workout-lane-raced (U-RACED) not removed: SKIPPED: state is Booted' "$root/out.txt")" 1

printf '#!/bin/sh\nexit 1\n' >"$root/bin/xcrun"
rm "$wt/raced/new.txt"
"$prune" --repo "$repo" --no-size --legacy-sims --apply >"$root/out.txt" 2>&1
expect "an unreadable simulator list stops --apply before it removes anything" \
    "$? $(ls -d "$wt/raced" "$dd/WorkoutTracker-raced")" "3 $dd/WorkoutTracker-raced
$wt/raced"

say
say "passed $pass, failed $fail"
[ "$fail" -eq 0 ] || exit 1
