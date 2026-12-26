# shellcheck shell=bash
exec 6>&2

try_flock() {
  python3 -c 'import fcntl, sys, time
for attempt in range(int(sys.argv[3])):
    if attempt: time.sleep(0.05)
    try: fcntl.flock(int(sys.argv[1]), getattr(fcntl, sys.argv[2]) | fcntl.LOCK_NB); break
    except BlockingIOError: pass
else: sys.exit(75)' "$1" "$2" "${3:-10}"
}

sim_flock() {
  local lock=/tmp/workout-verify-$1/lock rc=0
  try_flock 9 "$2" || rc=$?
  [ $rc -ne 75 ] || echo "$1 is held by a $(cat "$lock"); wait for it to finish, or use another simulator (lsof $lock lists every process holding it)" >&2
  [ $rc -eq 0 ] || exit $rc
}

# Simulators come only from a Simlock lease (ADR-0024). The grant's empty environment puts the device in
# Xcode's own set, so xcodebuild and xcrun simctl reach it by UDID.
need_simlock() {
  command -v simlock >/dev/null && return
  echo "simlock is not on PATH, and every simulator here comes from a Simlock lease; see .agents/skills/simlock/SKILL.md" >&6
  exit 78
}

# Prints "UDID LEASE-ID TTL-MS SECONDS-LEFT MODE" for the lease the caller's Simlock identity holds, or
# nothing. With a UDID, exits 2 unless that lease is on that device; 78 without simlock, 70 when it fails.
own_lease() {
  local who leases devices
  need_simlock
  # status --json names no device's UDID; list --devices does.
  who=$(simlock whoami 7>&- 8>&- 9>&-) && leases=$(simlock list --leases 7>&- 8>&- 9>&-) \
    && devices=$(simlock list --devices 7>&- 8>&- 9>&-) \
    || { echo "simlock whoami or list failed; run simlock doctor" >&6; exit 70; }
  printf '%s' "$devices" | WHO="$who" LEASES="$leases" UDID=$(printf %s "${1:-}" | tr '[:lower:]' '[:upper:]') python3 -c '
import json, os, sys, time
who = next(line.split(":", 1)[1].strip() for line in os.environ["WHO"].splitlines() if line.startswith("Principal:"))
devices = {d["id"]: d for d in json.load(sys.stdin) if d.get("driverDeviceId")}
udids = {key: d["driverDeviceId"].upper() for key, d in devices.items()}
mine = [(udids.get(l["deviceId"], "?"), l) for l in json.loads(os.environ["LEASES"]) if l["requesterId"] == who]
want = os.environ["UDID"]
for udid, lease in mine:
    if not want or udid == want:
        mode = devices.get(lease["deviceId"], {}).get("mode") or "unknown"
        print(udid, lease["id"], lease["ttlMs"], int(lease["ttlDeadline"] / 1000 - time.time()), mode)
        sys.exit(0)
if want:
    held = mine[0][0] if mine else "none"
    print(f"{want} is not the simulator of a Simlock lease you hold (yours: {held}); lease one first, see .agents/skills/simlock/SKILL.md", file=sys.stderr)
    sys.exit(2)'
}

# A device a lease hands over may have served another agent, so its run state is not ours.
forget_runs() {
  rm -f "/tmp/workout-verify-$1"/{pid,args,run,unnamed} "/tmp/workout-verify-$1"/refused.* "/tmp/workout-verify-$1"/reclaimed.*
}

simlock_refusal() {
  local code=$1 said=$2
  case $code in
    10|11) echo "Simlock had no free $sim_device simulator within WORKOUT_ADMIT_WAIT ($WORKOUT_ADMIT_WAIT s); the host is full, so retry later" >&6; exit 75 ;;
    13) echo "your Simlock identity already holds a lease ($(own_lease | awk '{print "simulator " $1 ", lease " $2}')); pass that simulator with --sim or SIM=, or simlock release its lease first" >&6; exit 75 ;;
    14) echo "Simlock took the lease back, so the simulator is gone; rerun to lease another" >&6; exit 69 ;;
    *) echo "simlock lease exited $code: ${said:-no message}" >&6; exit 70 ;;
  esac
}

# Takes a detached lease of a WORKOUT_LEASE_MODE device that Simlock keeps for $1 past its last renew,
# and sets sim, lease_id and lease_mode, the mode the grant names (ADR-0025).
detached_lease() {
  local wait=(--timeout "${WORKOUT_ADMIT_WAIT}s") err grant code=0 said parsed
  [ "$WORKOUT_ADMIT_WAIT" -gt 0 ] || wait=(--no-wait)
  err=$(mktemp "${TMPDIR:-/tmp}/workout-lease.XXXXXX")
  grant=$(simlock lease --platform ios --device "$sim_device" --os "$sim_runtime" --mode "$WORKOUT_LEASE_MODE" "${wait[@]}" \
    --detach --ttl "$1" 2>"$err" 7>&- 8>&- 9>&-) || code=$?
  said=$(tail -n 1 "$err")
  rm -f "$err"
  [ "$code" = 0 ] || simlock_refusal "$code" "$said"
  parsed=$(printf '%s\n' "$grant" | MODE="$WORKOUT_LEASE_MODE" python3 -c 'import json, os, sys; g = json.loads(sys.stdin.readline()); print(g["device"]["driverDeviceId"], g["lease"]["id"], g["device"].get("mode") or os.environ["MODE"])') \
    || { echo "simlock lease printed a grant this script cannot read: ${grant:0:300}" >&6; exit 70; }
  read -r sim lease_id lease_mode <<< "$parsed"
  forget_runs "$sim"
}

renew_lease() {
  local id=$1
  shift
  simlock lease renew "$id" "$@" >/dev/null 7>&- 8>&- 9>&- \
    || { echo "could not renew Simlock lease $id on $sim; lease again" >&6; exit 75; }
}

# A full lease asked for over a held slim one would run on a device without the services it was asked for,
# so it is refused rather than used. A held full lease serves a slim ask as it is.
fits_lease_mode() {
  local id=$1 mode=$2 what=$3
  [ "$WORKOUT_LEASE_MODE" = full ] && [ "$mode" = slim ] || return 0
  echo "your Simlock lease $id on $sim is slim, and $what asks for a full one (WORKOUT_LEASE_MODE=full); give it back with simlock release $id and rerun, or run on it with WORKOUT_LEASE_MODE=slim" >&6
  exit 2
}

# A verify run spans many calls, so its lease is detached, with a TTL of WORKOUT_LEASE_MINUTES
# that each call renews once half of it has passed. A shorter lease, as test-sim.sh keeps, gets that TTL.
# Sets sim to the lease's UDID, or to $1's, which must be the caller's own lease. With take, a caller
# holding no lease gets one, and one holding a slim lease while asking for full is refused; without, a
# caller holding none is refused, and stop and release stay open on any lease.
hold_lease() {
  local named=$1 take=${2:-} held id ttl left mode
  held=$(own_lease "$named") || exit
  if [ -n "$held" ]; then
    read -r sim id ttl left mode <<< "$held"
    [ -z "$take" ] || fits_lease_mode "$id" "$mode" "this verify call"
    if [ "$ttl" -lt $((WORKOUT_LEASE_MINUTES * 60000)) ]; then
      renew_lease "$id" --ttl "${WORKOUT_LEASE_MINUTES}m"
    elif [ $((left * 2000)) -lt "$ttl" ]; then
      renew_lease "$id"
    fi
    return 0
  fi
  [ -n "$take" ] || { echo "you hold no Simlock lease; verify.sh launch <fixture> takes one" >&6; exit 2; }
  echo "leasing a $WORKOUT_LEASE_MODE $sim_device simulator on iOS $sim_runtime from Simlock for $WORKOUT_LEASE_MINUTES min, renewed by each verify call" >&6
  detached_lease "${WORKOUT_LEASE_MINUTES}m"
  echo "simulator $sim (Simlock lease $lease_id, $lease_mode); verify.sh release gives it back" >&6
}

release_lease() {
  local held udid id
  held=$(own_lease "$1") || exit
  [ -n "$held" ] || { echo "you hold no Simlock lease"; return 0; }
  read -r udid id _ <<< "$held"
  simlock release "$id" >/dev/null 7>&- 8>&- 9>&- && echo "released Simlock lease $id on $udid"
}

# Claims $1, the simulator of a lease the caller holds, for one run: no other run starts on it while this
# script lives, and the host has room for the run.
claim_sim() {
  local who=$2 build=${3:-0} dir
  sim=$1
  dir=/tmp/workout-verify-$sim
  mkdir -p "$dir"
  exec 9>>"$dir/lock"
  sim_flock "$sim" LOCK_EX
  claimed_sim=$sim
  printf '%s (pid %s)\n' "$who" "$$" > "$dir/lock"
  settle_run "$sim"
  wait_until_clear "the host before running on $sim" admit_claim "$build"
  settle_run "$sim" "$who"
  simlock simctl bootstatus "$sim" -b >/dev/null 7>&- 8>&- 9>&- || { echo "simulator $sim did not boot" >&6; exit 69; }
}

admit_claim() { mem_clear && { [ "$1" = 0 ] || disk_clear; }; }

# A Live Activity outlives its app's process, so only an uninstall ends one from outside the app.
launched_with_live_activities() {
  [ -f "$1/args" ] && ! grep -q -- -UITEST_DISABLE_LIVE_ACTIVITIES "$1/args"
}

is_fixture_launch() {
  case $(ps -p "$1" -o args= 2>/dev/null) in *-UITEST_FIXTURE*) return 0 ;; esac
  return 1
}

require_lease() {
  local dir=/tmp/workout-verify-$1 owner run reclaimer idle
  owner=$(cat "$dir/run" 2>/dev/null) || true
  run=${VERIFY_RUN:-$owner}
  if [ -n "$run" ] && reclaimer=$(cat "$dir/reclaimed.$run" 2>/dev/null); then
    echo "run $run was reclaimed by $reclaimer; launch again: SIM=$1 ${VERIFY_RUN:+VERIFY_RUN=$run }$0 launch <fixture>" >&2
    exit 75
  fi
  [ -f "$dir/pid" ] && [ "$run" = "$owner" ] || return 0
  if [ -z "${VERIFY_RUN:-}" ]; then
    idle=$(idle_minutes "$dir/pid")
    [ -n "$idle" ] || return 0
    if [ "$idle" -ge "$WORKOUT_LEASE_MINUTES" ]; then
      is_fixture_launch "$(cat "$dir/pid" 2>/dev/null)" \
        && echo "the lease of verify run${run:+ $run} on $1 expired: last renewed $idle min ago, and the lease is $WORKOUT_LEASE_MINUTES min, so a claim may take its app${run:+; if the run is yours, name it with VERIFY_RUN=$run to keep it}" >&2
      return 0
    fi
  fi
  touch -c "$dir/pid"
}

idle_minutes() {
  python3 -c 'import os, sys, time
try: print(int((time.time() - os.stat(sys.argv[1]).st_mtime) // 60))
except FileNotFoundError: pass' "$1"
}

settle_run() {
  local dir=/tmp/workout-verify-$1 pid run idle stop abandoned=
  pid=$(cat "$dir/pid" 2>/dev/null) && is_fixture_launch "$pid" || return 0
  idle=$(idle_minutes "$dir/pid")
  [ -n "$idle" ] || return 0
  run=$(cat "$dir/run" 2>/dev/null) || true
  if [ -n "$run" ] && [ "$run" = "${VERIFY_RUN:-}" ]; then
    [ -n "${2:-}" ] || return 0
    echo "taking over the app of your own verify run $run on $1 (pid $pid)" >&2
  elif [ "$idle" -ge "$WORKOUT_LEASE_MINUTES" ]; then
    [ -n "${2:-}" ] || return 0
    echo "reclaimed $1 from verify run${run:+ $run} (pid $pid): its lease was last renewed $idle min ago, and the lease is $WORKOUT_LEASE_MINUTES min" >&2
    abandoned=1
  else
    stop="SIM=$1 ${run:+VERIFY_RUN=$run }$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.agents/skills/verify/verify.sh stop"
    echo "a verify run${run:+ $run} owns the app on $1 (pid $pid), last used $idle min ago; a claim takes it once it goes $WORKOUT_LEASE_MINUTES min unused. If it is yours, ${run:+rerun with VERIFY_RUN=$run or }run: $stop, else use another simulator" >&2
    exit 75
  fi
  if [ -n "$abandoned" ]; then
    [ -z "$run" ] || printf '%s%s (pid %s) at %s\n' "$2" "${VERIFY_RUN:+ of run $VERIFY_RUN}" "$$" "$(date '+%Y-%m-%d %H:%M:%S')" \
      > "$dir/reclaimed.$run"
    xcrun simctl terminate "$1" com.sunnypatel.WorkoutTracker 8>&- 9>&- 2>/dev/null || true
  fi
  if launched_with_live_activities "$dir"; then
    xcrun simctl uninstall "$1" com.sunnypatel.WorkoutTracker 8>&- 9>&- || echo "could not uninstall the app on $1; a Live Activity run $run started may still be on it" >&2
  fi
  [ -z "$abandoned" ] || rm -f "$dir/pid" "$dir/args"
}

host_knob() {
  local name=$1 default=$2 min=$3 value
  eval "value=\${$name:-$default}"
  case $value in
    ''|*[!0-9]*) echo "$name must be a whole number: $value" >&6; exit 2 ;;
  esac
  [ "$value" -ge "$min" ] || { echo "$name must be at least $min: $value" >&6; exit 2; }
  eval "$name=\$value"
}

wait_until_clear() {
  local what=$1 start waited said=-60
  shift
  start=$(date +%s)
  while ! "$@"; do
    waited=$(($(date +%s) - start))
    if [ "$waited" -ge "$WORKOUT_ADMIT_WAIT" ]; then
      echo "gave up after $waited s waiting for $what: $busy_reason" >&6
      exit 75
    fi
    if [ $((waited - said)) -ge 60 ]; then
      echo "waiting up to $WORKOUT_ADMIT_WAIT s for $what: $busy_reason" >&6
      said=$waited
    fi
    sleep 2 7>&- 8>&- 9>&-
  done
  [ "$said" -lt 0 ] || echo "went ahead after $(($(date +%s) - start)) s" >&6
}

# Linux has no kern.memorystatus_level, so there it holds nothing.
mem_clear() {
  local reading
  [ "$WORKOUT_MEM_FLOOR" -gt 0 ] || return 0
  if ! reading=$(PATH=$PATH:/usr/sbin sysctl -n kern.memorystatus_level 2>&1); then
    [ "$(uname)" = Darwin ] || return 0
    busy_reason="sysctl -n kern.memorystatus_level failed: $reading"
    return 1
  fi
  case $reading in
    ''|*[!0-9]*) busy_reason="sysctl -n kern.memorystatus_level printed no free-memory percent: $reading" ;;
    *) [ "$reading" -lt "$WORKOUT_MEM_FLOOR" ] || return 0
      busy_reason="free memory is $reading%, under the floor of $WORKOUT_MEM_FLOOR% (WORKOUT_MEM_FLOOR)" ;;
  esac
  return 1
}

# The volumes a build writes: the checkout's .build and, under HOME, DerivedData and the simulators.
disk_clear() {
  local reading free path
  [ "$WORKOUT_DISK_FLOOR" -gt 0 ] || return 0
  for path in "$sim_lock_checkout" "$HOME"; do
    if ! reading=$(df -Pk "$path" 2>&1); then
      busy_reason="df -Pk $path failed: $reading"
      return 1
    fi
    free=$(awk 'NR == 2 && $4 ~ /^[0-9]+$/ { print int($4 / 1024) }' <<< "$reading")
    [ -n "$free" ] || { busy_reason="df -Pk $path printed no free space: $reading"; return 1; }
    [ "$free" -lt "$WORKOUT_DISK_FLOOR" ] || continue
    busy_reason="free disk is $free MB on the volume holding $path, under the floor of $WORKOUT_DISK_FLOOR MB (WORKOUT_DISK_FLOOR) a build needs"
    return 1
  done
}

# Every heavy build on this Mac takes one of hostgate's host-wide slots, shared with every repo on it.
# hostgate's own lines go to fd 6, the caller's stderr. With --log FILE the command's output goes to
# FILE; redirecting the whole call would bury hostgate's wait lines in it. scripts/dev-usage.sh record
# meters the command inside the slot, so its row leaves out the wait, and names the simulator when the
# caller's sim is set. --unmetered, given first, is for a command that meters its own builds and tests.
with_build_slot() {
  local log= metered=1
  [ "${1:-}" != --unmetered ] || { metered=; shift; }
  [ "${1:-}" != --log ] || { log=$2; shift 2; }
  [ -z "$metered" ] || set -- "$sim_lock_checkout/scripts/dev-usage.sh" record "${1##*/}${2:+ $2}" ${sim:+--sim "$sim"} -- "$@"
  [ -n "${HOSTGATE_SLOT:-}" ] || wait_until_clear "free disk" disk_clear
  if [ -n "$log" ]; then
    hostgate_run sh -c 'exec "$@" >"$0" 2>&1' "$log" "$@"
  else
    hostgate_run "$@"
  fi
}

# Runs "$@". With slot_stoppable set it runs as a job the shell waits on, its pid and stamp in slot_job and
# slot_job_stamp, so a trapped signal runs its trap at once rather than when the build ends, and the trap
# can stop the job. Such a job starts with SIGINT ignored, so only a caller whose traps stop it sets
# slot_stoppable, after sourcing same-process.sh.
slot_run() {
  [ -n "${slot_stoppable:-}" ] || { "$@"; return; }
  local rc=0
  "$@" &
  slot_job=$! slot_job_stamp=$(proc_stamp "$!")
  wait "$slot_job" || rc=$?
  slot_job=
  return "$rc"
}

# Runs the command through hostgate run, or directly with one loud line when hostgate is missing, or
# when it fails before it starts the command. Exits as the command does, or 75, saying what to do
# next, when hostgate gave up waiting for a slot.
hostgate_run() {
  local pin have wait=() started rc=0 install="gh api -H 'Accept: application/vnd.github.raw' repos/Sunnshiine/hostgate/contents/install | sh"
  pin=$(cat "$sim_lock_checkout/scripts/hostgate-version")
  if ! command -v hostgate >/dev/null; then
    echo "hostgate is not on PATH, so this build takes no host-wide slot and may stall every other agent; install it: $install" >&6
    slot_run "$@" 6>&-
    return
  fi
  have=$(hostgate --version 2>/dev/null) || have=unknown
  older_version "$have" "$pin" \
    && echo "hostgate $have is older than the $pin this repo pins (scripts/hostgate-version); update it: $install" >&6
  [ -z "$admit_wait_set" ] || wait=(--wait "$WORKOUT_ADMIT_WAIT")
  # The command removes this file as it starts, so a file left after a run means hostgate never
  # started it, whatever its status. HOSTGATE_PIN_FILE registers the pin, so `hostgate check` warns once
  # the installed hostgate falls behind it.
  started=$(mktemp) || exit 70
  slot_run env HOSTGATE_PIN_FILE="$sim_lock_checkout/scripts/hostgate-version" hostgate run --label "workout-app:${slot_label:-${0##*/}}" ${wait[@]+"${wait[@]}"} \
    -- sh -c 'rm -f "$0" && exec "$@"' "$started" "$@" 2>&6 6>&- || rc=$?
  if [ -e "$started" ]; then
    rm -f "$started"
    case $rc in
      75)
        echo "no host-wide build slot came free in time, so nothing was built; \`hostgate status\` names who holds them. Rerun when one frees, or wait longer with WORKOUT_ADMIT_WAIT=<seconds>" >&6
        ;;
      69) ;;
      129 | 1[3-9][0-9] | 2[0-9][0-9])
        echo "hostgate run was stopped by signal $((rc - 128)) before it started the build, so nothing was built" >&6
        ;;
      *)
        echo "hostgate run failed (exit $rc) before it started the build, so this build takes no host-wide slot and may stall every other agent; reinstall it: $install" >&6
        rc=0
        slot_run "$@" 6>&- || rc=$?
        ;;
    esac
  fi
  return $rc
}

# True when version $1 is lower than $2, or is not MAJOR.MINOR.PATCH.
older_version() {
  local a b i
  [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 0
  IFS=. read -ra a <<< "$1"
  IFS=. read -ra b <<< "$2"
  for i in 0 1 2; do
    [ "${a[i]}" -eq "${b[i]}" ] || { [ "${a[i]}" -lt "${b[i]}" ]; return; }
  done
  return 1
}

require_sim_free() {
  [ -f "/tmp/workout-verify-$1/lock" ] || return 0
  sim_flock "$1" LOCK_SH 9<"/tmp/workout-verify-$1/lock"
}

host_knob WORKOUT_MEM_FLOOR 25 0
host_knob WORKOUT_DISK_FLOOR 5120 0
admit_wait_set=${WORKOUT_ADMIT_WAIT:+1}
host_knob WORKOUT_ADMIT_WAIT 540 0
host_knob WORKOUT_LEASE_MINUTES 60 1
WORKOUT_LEASE_MODE=${WORKOUT_LEASE_MODE:-slim}
case $WORKOUT_LEASE_MODE in
  slim|full) ;;
  *) echo "WORKOUT_LEASE_MODE must be slim or full: $WORKOUT_LEASE_MODE" >&6; exit 2 ;;
esac
sim_device='iPhone 17 Pro'
sim_runtime=27.0
sim_lock_checkout=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
host_lock_dir=${WORKOUT_HOST_LOCK_DIR:-/tmp/workout-host-locks}
mkdir -p "$host_lock_dir"
