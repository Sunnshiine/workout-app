# shellcheck shell=bash
# The simulators workout-app made before every simulator came from Simlock (ADR-0024).
legacy_sim_idle_days=30

# Prints "<remove|keep><TAB><udid><TAB><name><TAB><KB><TAB><last used><TAB><reason>" for each one.
# The deleted scripts/sim-pool.sh made every workout-lane-* and workout-template-v* device.
# sheet-tab-lane was made by hand, so it counts only while this app is all that is installed on it.
legacy_sims() {
  local listing
  listing=$(xcrun simctl list devices -j) || return
  printf '%s' "$listing" | python3 -c '
import datetime, glob, json, os, plistlib, re, sys

POOL = re.compile(r"workout-lane-[A-Za-z0-9][A-Za-z0-9._-]{0,63}|workout-template-v[0-9]+(-building)?")
APP = re.compile(r"com\.sunnypatel\.WorkoutTracker(UITests\.xctrunner)?")
idle_days = int(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc)

def only_this_app(device):
    ids = []
    for plist in glob.glob(os.path.join(device["dataPath"], "Containers/Bundle/Application/*/*.app/Info.plist")):
        with open(plist, "rb") as f: ids.append(plistlib.load(f)["CFBundleIdentifier"])
    return bool(ids) and all(APP.fullmatch(i) for i in ids)

def judge(device):
    if device["name"] == "sheet-tab-lane":
        try: ours = only_this_app(device)
        except Exception: ours = False
        if not ours: return "keep", "not provably workout-app: WorkoutTracker is not all that is installed"
        proof = "only WorkoutTracker is installed"
    else:
        proof = "named by sim-pool.sh"
    if device["state"] != "Shutdown": return "keep", "state is " + device["state"]
    try: used = datetime.datetime.strptime(device["lastUsedAt"], "%Y-%m-%dT%H:%M:%SZ")
    except (KeyError, ValueError): return "keep", "last use unknown"
    days = (now - used.replace(tzinfo=datetime.timezone.utc)).days
    if days < idle_days: return "keep", f"used {days}d ago, threshold {idle_days}d"
    return "remove", f"{proof}, idle {days}d"

for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["name"] != "sheet-tab-lane" and not POOL.fullmatch(d["name"]): continue
        verdict, reason = judge(d)
        print(verdict, d["udid"], d["name"], d.get("dataPathSize", 0) // 1024, d.get("lastUsedAt", "-")[:10], reason, sep="\t")
' "$legacy_sim_idle_days"
}

# Judges the simulator again first, because the scan is minutes old by now.
# simlock simctl refuses delete, and Simlock never made these, so this goes to simctl itself.
delete_legacy_sim() {
  local now
  now=$(legacy_sims | awk -F '\t' -v u="$1" '$2 == u { print $1 "\t" $6 }')
  case $now in
    remove*) xcrun simctl delete "$1" ;;
    *) echo "SKIPPED: ${now#*$'\t'}" >&2; return 1 ;;
  esac
}
