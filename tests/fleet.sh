#!/usr/bin/env bash
# tests/fleet.sh — fleet status/start/stop, --json output, and multi-VM install guard.
#
# The clock is controlled: `date` is a stub answering CLOCK_EPOCH, and every
# fixture's timestamp is an offset from the same epoch, so the suite never
# observes the host's clock (#357).
#
# Run:  bash tests/fleet.sh
# Exit: 0 when every case passes, 1 otherwise.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export HOME="$TMP/home"
mkdir -p "$HOME/.config/homefield" "$TMP/bin"
export PATH="$TMP/bin:$PATH"

calls="$TMP/calls"
: > "$calls"

# Stub limactl and gh so nothing touches the real machine or GitHub.
cat > "$TMP/bin/limactl" <<'EOF'
#!/usr/bin/env bash
case "${1-}" in
  --version) echo "limactl version 2.3.0" ;;
esac
exit 0
EOF
cat > "$TMP/bin/gh" <<'EOF'
#!/usr/bin/env bash
# The hosted-activity test drives the demand filter's real jq: the canned
# pages are JSON (GH_RUNS_QUEUED_JSON, GH_RUNS_PROGRESS_JSON, one jobs file
# per run id under GH_JOBS_DIR), and this stub applies the call's --jq to
# them with the system jq, the way gh does. Everything else succeeds
# silently, the way the function level stubs above assume.
case "${GH_MODE:-}" in
  hosted-activity)
    expr="" prev=""
    for a in "$@"; do
      [ "$prev" = "--jq" ] && expr="$a"
      prev="$a"
    done
    case "$*" in
      *"actions/runs?"*)
        if [ "${GH_RUNS_FAIL:-}" = 1 ]; then echo "gh: HTTP 500" >&2; exit 1; fi
        case "$*" in
          *status=queued*) jq -r "${expr:-.}" "$GH_RUNS_QUEUED_JSON" 2>/dev/null ;;
          *status=in_progress*) jq -r "${expr:-.}" "$GH_RUNS_PROGRESS_JSON" 2>/dev/null ;;
        esac
        exit 0 ;;
      *"actions/runs/"*"/jobs"*)
        if [ "${GH_JOBS_FAIL:-}" = 1 ]; then echo "gh: HTTP 502" >&2; exit 1; fi
        run="$(printf '%s' "$*" | sed -n 's|.*/actions/runs/\([0-9]*\)/jobs.*|\1|p')"
        jq -r "${expr:-.}" "$GH_JOBS_DIR/$run.json" 2>/dev/null
        exit 0 ;;
    esac
    ;;
esac
exit 0
EOF
cat > "$TMP/bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1-}" in
  -s) echo "Darwin" ;;
  -m) echo "arm64" ;;
  *) /usr/bin/uname "$@" ;;
esac
EOF
# default_name (the spare's runner-name check) and scale_headroom (the
# create budget) read this Mac's name and resources; the stubs answer a
# fixed Mac with room for one more small VM.
cat > "$TMP/bin/scutil" <<'EOF'
#!/usr/bin/env bash
[ "${SCUTIL_FAIL:-}" = 1 ] && exit 1
echo "${SCUTIL_NAME:-Test-Mac}"
EOF
cat > "$TMP/bin/sysctl" <<'EOF'
#!/usr/bin/env bash
case "${1-}" in
  -n) case "$2" in
        hw.ncpu) echo "${SYSCTL_CORES:-16}" ;;
        hw.memsize) echo "${SYSCTL_MEM:-34359738368}" ;;
        *) exit 1 ;;
      esac ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/limactl" "$TMP/bin/gh" "$TMP/bin/uname" "$TMP/bin/scutil" "$TMP/bin/sysctl"

# A controlled clock: the tick reads `date +%s` (the demand wait, the idle
# cooldown, the last-tick record) and the fixtures build their offsets from
# the same constant, so nothing here observes the host's clock — the suite's
# rule is that tests never observe ambient host state, time included (#357).
# The formats are the ones bin/ uses: %s for arithmetic, the formatted form
# for the record's *_at lines; anything else fails loudly, the way routing.sh's
# stub does.
export CLOCK_EPOCH=1700000000
cat > "$TMP/bin/date" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "+%s") printf '%s\n' "${CLOCK_EPOCH:?CLOCK_EPOCH not set}" ;;
  "+%Y-%m-%d %H:%M:%S") printf '2023-11-14 22:13:20\n' ;;
  *) echo "date stub: unsupported format: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/date"

# Source bin/homefield in a subshell-safe way.
# shellcheck disable=SC2034
HOMEFIELD_SOURCE_ONLY=1
# shellcheck source=bin/homefield
. "$ROOT/bin/homefield"

MOCK_MODE="empty"

# The stubs below replace the real functions the code under test calls
# (bin/homefield's modules): the suite drives fleet_watch_tick and friends,
# which call these by name, so shellcheck never sees a call here.
# shellcheck disable=SC2329
vm_instances() {
  case "$MOCK_MODE" in
    empty) return 0 ;;
    multi) printf '%s\n' "homefield-1" "homefield-2" ;;
    busy|single|unknown_job) printf '%s\n' "homefield-1" ;;
  esac
}

# shellcheck disable=SC2034
st_collect() {
  # The real st_collect resets the runner's details between VMs; this mock
  # mirrors that, so a stopped VM does not inherit the previous one's name.
  ST_NAME="" ST_URL="" ST_ID="" ST_GH_STATUS=""
  case "$MOCK_MODE:$INSTANCE" in
    multi:homefield-1)
      ST_STATUS="Running"
      ST_NAME="mac-1"
      ST_GH="listed"
      ST_GH_STATUS="online"
      ST_SVC="running"
      ST_JOB="idle"
      ;;
    multi:homefield-2)
      # Simulate a stopped VM where real st_collect returns without resetting ST_NAME.
      ST_STATUS="Stopped"
      ST_GH="not_checked"
      ST_SVC="unknown"
      ST_JOB="unknown"
      ;;
    busy:homefield-1|single:homefield-1)
      ST_STATUS="Running"
      ST_NAME="mac-1"
      ST_GH="listed"
      ST_GH_STATUS="online"
      ST_SVC="running"
      ST_JOB="running"
      ;;
    unknown_job:homefield-1)
      ST_STATUS="Running"
      ST_NAME="mac-1"
      ST_GH="listed"
      ST_GH_STATUS="online"
      ST_SVC="running"
      ST_JOB="unknown"
      ;;
  esac
}

# shellcheck disable=SC2329  # stub: the code under test calls it by name
state_get() {
  if [ "$1" = "ephemeral" ] && [ "$INSTANCE" = "homefield-2" ]; then
    echo "1"
  fi
}

# 1. Empty fleet (human + JSON)
MOCK_MODE="empty"
out="$(cmd_fleet 2>&1)"; rc=$?
record "fleet empty: exits 0 and prints message" "0/yes" "$rc/$(has "$out" 'No HomeField VMs found')"

out="$(cmd_fleet --json 2>&1)"; rc=$?
record "fleet empty --json: exits 0 and empty array" "0/yes" \
  "$rc/$(has "$out" '{"total":0,"online":0,"idle":0,"busy":0,"offline":0,"vms":[]}')"

# 2. Multi-VM fleet status (human + JSON)
MOCK_MODE="multi"
out="$(cmd_fleet status 2>&1)"; rc=$?
record "fleet status: exits 0" "0" "$rc"
record "fleet status: prints header and both VMs" "yes/yes/yes" \
  "$(has "$out" 'INSTANCE')/$(has "$out" 'homefield-1')/$(has "$out" 'homefield-2')"
record "fleet status: shows persistent and ephemeral modes" "yes/yes" \
  "$(has "$out" 'persistent')/$(has "$out" 'ephemeral')"
record "fleet status: prints fleet totals" "yes" \
  "$(has "$out" 'Fleet: 2 total, 1 online (1 idle, 0 busy), 1 offline')"

out="$(cmd_fleet status --json 2>&1)"; rc=$?
record "fleet status --json: exits 0" "0" "$rc"
json_ok="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["total"] == 2 and d["online"] == 1 and d["idle"] == 1 and d["busy"] == 0 and d["offline"] == 1
assert len(d["vms"]) == 2
assert d["vms"][0]["instance"] == "homefield-1" and d["vms"][0]["github"] == "online" and d["vms"][0]["mode"] == "persistent"
assert d["vms"][1]["instance"] == "homefield-2" and d["vms"][1]["runner"] == "—" and d["vms"][1]["github"] == "not_checked" and d["vms"][1]["mode"] == "ephemeral"
print("ok")
' "$out" 2>/dev/null || echo bad)"
record "fleet status --json: valid schema and counts" "ok" "$json_ok"

# 3. Busy runner counted under online + busy
MOCK_MODE="busy"
out="$(cmd_fleet --json 2>&1)"
json_busy="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["total"] == 1 and d["online"] == 1 and d["idle"] == 0 and d["busy"] == 1 and d["offline"] == 0
print("ok")
' "$out" 2>/dev/null || echo bad)"
record "fleet --json: counts busy runner under online+busy" "ok" "$json_busy"

# 3b. Unknown job state counted under online, not idle or busy
MOCK_MODE="unknown_job"
out="$(cmd_fleet --json 2>&1)"
json_unk="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["total"] == 1 and d["online"] == 1 and d["idle"] == 0 and d["busy"] == 0 and d["offline"] == 0
print("ok")
' "$out" 2>/dev/null || echo bad)"
record "fleet --json: keeps unknown job out of idle and busy" "ok" "$json_unk"

# 4. fleet start and fleet stop dispatch
vm_dispatch() {
  echo "$1:$2" >> "$calls"
}
out="$(cmd_fleet start 2>&1)"; rc=$?
record "fleet start: dispatches start_single and prints summary" "0/1/yes" \
  "$rc/$(called '^start:start_single$')/$(has "$out" 'Fleet: 1 total')"

out="$(cmd_fleet stop 2>&1)"; rc=$?
record "fleet stop: dispatches stop_single" "0/1" \
  "$rc/$(called '^stop:stop_single$')"

# 5. Argument validation
rc=0
out="$(cmd_fleet bogus 2>&1)" || rc=$?
record "fleet bogus: fails" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" 'unknown fleet subcommand')"

rc=0
out="$(cmd_fleet start --json 2>&1)" || rc=$?
record "fleet start --json: fails" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" 'only supported with')"

# 6. Multi-VM registration warning in cmd_install
# Stub everything after the warning so cmd_install stops right at prepare_registration.
MOCK_MODE="single"
INSTANCE="homefield-2"
# shellcheck disable=SC2034
vm_lookup() { VM_STATUS=""; }
cmd_preflight() { return 0; }
prepare_registration() { return 99; }
rc=0
out="$(cmd_install --url https://github.com/org/repo 2>&1)" || rc=$?
record "cmd_install with existing VM: logs CPU/RAM budget warning" "yes/yes" \
  "$(has "$out" '1 other HomeField VM(s) already exist')/$(has "$out" 'Scaling on one Mac')"

# ── The demand scaler's tick: scale-to-zero and wake-from-zero (#291, #305) ──
# The tick is driven through fleet_watch_tick with every boundary stubbed —
# Lima (vm_instances, vm_status_of, job_running), GitHub (the demand
# lookups, the runner list, the runner's online status), the scaler
# subprocess (scale_exec) and the watcher's wake helpers — while the
# records are real files under a temp HOMEFIELD_STATE_DIR, so the wake
# flag and the primaries record are asserted as files. The tick is the
# only entry point: cmd_fleet watch's loop wrapper is argument handling.

export HOMEFIELD_STATE_DIR="$TMP/state"
mkdir -p "$HOMEFIELD_STATE_DIR/route-watcher"

# shellcheck disable=SC2329  # stub: the code under test calls it by name
scale_exec() {
  printf '%s\n' "scale:$*" >>"$calls"
  case "$1 $2" in
    "stop --instance")
      ZERO_STOPPED="$ZERO_STOPPED ${3:-}"
      return "${SCALE_STOP_RC:-0}"
      ;;
    "start --instance")
      # START_FAILS names VMs whose start fails and leaves them Stopped;
      # START_RC is what a start that brought the VM up exits with.
      case " ${START_FAILS:-} " in *" ${3:-} "*) return 1 ;; esac
      return "${START_RC:-0}"
      ;;
    "upgrade --instance") return "${UPGRADE_RC:-0}" ;;
  esac
  return 0
}
route_watcher_is_running() { return 1; }
adopt_nap() { return 0; }
job_running() {
  case "$INSTANCE" in
    homefield-2) return "${JOB2_RC:-1}" ;;
  esac
  return "$JOB_RC"
}
# shellcheck disable=SC2034  # read by the scaler through load_runner_settings
load_runner_settings() {
  RS_NAME="mac-1"
  # A real read goes through the guest's .runner: a VM that is neither
  # Running nor just started by this tick has nothing to read, so the
  # read returns nothing — the spare pass must read the identity before
  # it stops the VM, and the wake reads it only after its start.
  if [ -n "${RS_READ_FAIL:-}" ]; then
    RS_NAME=""
    RS_URL=""
    RS_ID=""
    return 0
  fi
  local st
  st="$(vm_status_of "${INSTANCE:-}")" || st=""
  if [ "$st" != "Running" ] &&
    ! grep -q "^scale:start --instance ${INSTANCE:-}\$" "$calls" 2>/dev/null; then
    RS_NAME=""
    RS_URL=""
    RS_ID=""
    return 0
  fi
  case "$INSTANCE" in
    homefield-2)
      RS_ID="2"
      RS_URL="${RS_URL_2:-https://github.com/org/repo}"
      ;;
    *)
      RS_ID="1"
      RS_URL="${RS_URL_1:-https://github.com/org/repo}"
      ;;
  esac
}
runners_on_github() {
  if [ -n "${GH_ROWS_FAIL:-}" ]; then return 1; fi
  # GH_ROWS overrides the scope's runner list (escape sequences read the
  # way gh's --jq prints them: id, name, status, labels per line).
  if [ -n "${GH_ROWS:-}" ]; then printf '%b\n' "$GH_ROWS"; return 0; fi
  printf '1\tmac-1\tonline\tself-hosted,linux,arm64,homefield-ci\n';
}
# runner_serves_repo stub: SERVES_RC answers for every runner; SERVES_ID
# narrows the answer to that runner id (SERVES_RC_OTHER for the rest).
runner_serves_repo() {
  if [ -n "${SERVES_ID:-}" ] && [ "$2" != "$SERVES_ID" ]; then
    return "${SERVES_RC_OTHER:-0}"
  fi
  return "${SERVES_RC:-0}"
}
# The stubs below replace the real functions the scaler calls by name, so
# the checker never sees a call in this file.
# shellcheck disable=SC2034,SC2329  # read by the scaler through runner_on_github; the code under test calls it
runner_on_github() { RUNNER_GH_STATUS="online"; return 0; }
route_start_restore() { printf 'restore:%s:%s\n' "$1" "$2" >>"$calls"; return "${RESTORE_RC:-0}"; }
# shellcheck disable=SC2329  # stub: the code under test calls it by name
queued_wait_since() { [ -n "$QUEUED_SINCE" ] && printf '%s\n' "$QUEUED_SINCE"; return 0; }
# shellcheck disable=SC2329  # stub: the code under test calls it by name
hosted_activity_since() { [ -n "$HOSTED_SINCE" ] && printf '%s\n' "$HOSTED_SINCE"; return 0; }
vm_instances() {
  # FLEET_LIST is space-separated: one line per VM, the way Lima lists.
  local n
  for n in $FLEET_LIST; do
    printf '%s\n' "$n"
  done
}
vm_status_of() {
  # A VM the tick started earlier in this test reads Running, the way
  # Lima answers after a start: the wake's partial-failure path asks
  # Lima whether the start landed. ($calls is per test, so a start from
  # an earlier test does not leak into this one.)
  case " ${START_FAILS:-} " in
    *" $1 "*) echo "Stopped"; return 0 ;;
  esac
  if grep -q "^scale:start --instance $1\$" "$calls" 2>/dev/null; then
    echo "Running"
    return 0
  fi
  # ZERO_STOPPED is a space-separated set: a VM the scaler stopped this or
  # an earlier tick reads Stopped, the way Lima would answer.
  case " $ZERO_STOPPED " in
    *" $1 "*)
      echo "Stopped"
      return 0
      ;;
  esac
  case "$1" in
    homefield-1) echo "${VM1_STATUS-Running}" ;;
    homefield-2) echo "${VM2_STATUS-Running}" ;;
    homefield-3) echo "${VM3_STATUS-Stopped}" ;;
    *) echo "Stopped" ;;
  esac
}
state_get() {
  if [ "$1" = "ephemeral" ] && [ "$INSTANCE" = "${EPH_VM:-}" ]; then
    echo "1"
  elif [ "$1" = "auto_route" ] && [ "${AUTO_ROUTE:-}" = "1" ]; then
    echo "1"
  elif [ "$1" = "tool_version" ]; then
    printf '%s\n' "${TOOL_VM:-}"
  elif [ "$1" = "presets" ] && [ -n "${STATE_PRESETS:-}" ]; then
    printf '%s\n' "$STATE_PRESETS"
  fi
}

# The grow path reads the primary's hooks and saved packages through the
# guest: the test answers from GUEST_LS (the provision.d listing,
# newline-separated), GUEST_CKSUMS (the hooks' cksum lines, the way the
# guest's cksum prints them) and GUEST_PKGS_LIST (the saved extra
# packages).
guest() {
  case "$*" in
    *cksum*) printf '%s\n' "${GUEST_CKSUMS:-}" ;;
    *provision.d*) printf '%s\n' "${GUEST_LS:-}" ;;
    *extra-packages*) printf '%s' "${GUEST_PKGS_LIST:-}" ;;
    *) return 0 ;;
  esac
}

RECORDS="$HOMEFIELD_STATE_DIR/route-watcher"
VM1_STATUS="Running"
VM2_STATUS="Running"
JOB_RC=1
JOB2_RC=1
QUEUED_SINCE=""
HOSTED_SINCE=""
AUTO_ROUTE=""
ZERO_STOPPED=""
SCALE_STOP_RC=0
FLEET_LIST="homefield-1"
# shellcheck disable=SC2034  # read by the stubs above
HOMEFIELD_SCALE_ZERO=""

# 7. Scale-to-zero: the opt-in stops the fleet's own idle VM and writes its
# dark line
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=1
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/routing" \
  "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "scale-to-zero: stops the idle own VM through the real stop" "1/yes" \
  "$(called '^scale:stop --instance homefield-1$')/$(has "$out" 'scaled to zero')"
record "scale-to-zero: the stopped VM's dark line is written" "yes" \
  "$(grep -q '^homefield-1|https://github.com/org/repo|homefield-ci|1$' "$RECORDS/scale-dark" && echo yes || echo no)"

# 8. Scale-to-zero is opt-in: off by default the idle VM stays up
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=""
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "scale-to-zero: off by default, the idle VM stays up" "0/0/0" \
  "$rc/$(called '^scale:stop')/$(called 'scaled to zero')"

# 9. Scale-to-zero needs the idle clock to prove the cooldown: a VM seen
# Running again starts a fresh stamp, so a fresh line means no stop
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=1
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(date +%s)" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "scale-to-zero: a fresh idle clock, the cooldown is not proven" "0/0/0" \
  "$rc/$(called '^scale:stop')/$(called 'scaled to zero')"

# 10. Wake-from-zero: queued demand starts the dark VM
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=""
VM1_STATUS="Stopped"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: queued demand starts the dark VM" "1/yes" \
  "$(called '^scale:start --instance homefield-1$')/$(has "$out" 'from zero')"
record "wake-from-zero: the runner comes online before the restore is asked" "1" \
  "$(called '^restore:https://github.com/org/repo:mac-1$')"
record "wake-from-zero: the dark line is dropped once the VM is up" "no" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && echo yes || echo no)"

# 11. Wake-from-zero: hosted activity on a flipped repo wakes at once
rm -f "$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/autoflip"
HOSTED_SINCE="$(( $(date +%s) - 5 ))"
QUEUED_SINCE=""
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: hosted activity wakes at once, no wait" "1/yes" \
  "$(called '^scale:start --instance homefield-1$')/$(has "$out" 'hosted runners')"

# 11b. The wake passes the autoflip entry's option fields to the demand
# lookup (#315): a six-field entry carries the consumer's guard options, a
# legacy three-field entry carries none and is asked without a profile —
# every active run counts, the permissive model — instead of being read as
# the guard's defaults (which would silence a simple-mode repository's
# push and schedule demand). The function stub records its arguments.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
hosted_activity_since() {
  printf 'hosted-activity:%s\n' "$*" >>"$calls"
  [ -n "${HOSTED_SINCE:-}" ] && printf '%s\n' "$HOSTED_SINCE"
  return 0
}
printf 'homefield-ci org/repo github.com push local simple\n' >"$HOMEFIELD_STATE_DIR/autoflip"
HOSTED_SINCE="$(( $(date +%s) - 5 ))"
QUEUED_SINCE=""
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "wake-from-zero: the entry's option fields reach the demand lookup" "1" \
  "$(called '^hosted-activity:org/repo github.com push local simple$')"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/autoflip"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "wake-from-zero: a legacy three-field entry is asked without a profile" "1" \
  "$(called '^hosted-activity:org/repo github.com$')"
# Restore the suite's function-level stub for the sections below.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
hosted_activity_since() { [ -n "${HOSTED_SINCE:-}" ] && printf '%s\n' "$HOSTED_SINCE"; return 0; }

# 12. A hand-stopped VM stays down: no dark line, no wake
rm -f "$RECORDS/scale-dark" "$HOMEFIELD_STATE_DIR/autoflip"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: a hand-stopped VM stays down (no dark line)" "0/0/yes" \
  "$rc/$(called '^scale:start')/$(has "$out" 'no VM the scaler stopped is dark')"

# 13. A dark line is dropped the moment its VM is seen Running
VM1_STATUS="Running"
QUEUED_SINCE=""
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
fleet_watch_tick >/dev/null 2>&1 || true
record "the dark line drops the moment its VM is Running" "no" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && echo yes || echo no)"

# 14. An unreadable VM status blocks the wake (fail safe)
VM1_STATUS=""
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
printf '%s|https://github.com/org/repo|homefield-ci|1|%s|0\n' \
  "homefield-1" "$(( $(date +%s) - 10 ))" >"$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: an unreadable status blocks the wake (fail safe)" "0/nonzero/yes" \
  "$(called '^scale:start')/$(nonzero "$rc")/$(has "$out" 'not waking a dark fleet')"

# 15. The restore retry: a Running online auto_route VM restores flipped repos
VM1_STATUS="Running"
QUEUED_SINCE=""
AUTO_ROUTE=1
rm -f "$RECORDS/scale-dark" "$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "the restore retry: a Running online auto_route VM restores flipped repos" "1/0" \
  "$(called '^restore:https://github.com/org/repo:mac-1$')/$(nonzero "$rc")"

# 15b. The wake's online wait retries (#342): a runner that comes online in
# the wake's second round is waited out, not given up on — one slow boot
# must not spend the whole wake on a single wait. The stub answers offline
# for the first runner-list poll, online after; the polls are counted in the
# suite's call log, because the tick runs in a command substitution. The
# clock is the suite's controlled one: the fixture's queued-since and the
# tick's now both read CLOCK_EPOCH, so the queued job has always waited
# ~1000 s.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() {
  printf 'wake-poll\n' >>"$calls"
  if [ "$(called '^wake-poll$')" -le "${WAKE_OFFLINE_FIRST:-0}" ]; then
    RUNNER_GH_STATUS="offline"
  else
    RUNNER_GH_STATUS="online"
  fi
  return 0
}
HOMEFIELD_SCALE_ZERO=""
VM1_STATUS="Stopped"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(HOMEFIELD_WATCH_WAKE_WAIT=1 HOMEFIELD_WATCH_WAKE_ROUNDS=2 \
  HOMEFIELD_WATCH_WAKE_BACKOFF=0 WAKE_OFFLINE_FIRST=1 fleet_watch_tick 2>&1)" || rc=$?
record "the wake's rounds wait out a slow runner: started and restored" "1/1/0" \
  "$(called '^scale:start --instance homefield-1$')/$(called '^restore:https://github.com/org/repo:mac-1$')/$(nonzero "$rc")"
record "...the runner was polled twice before it came online" "2" "$(called '^wake-poll$')"

# ...and a runner offline through every round: the wake gives up after the
# rounds, the start still counts (the VM is up), and the tick fails loudly.
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(HOMEFIELD_WATCH_WAKE_WAIT=1 HOMEFIELD_WATCH_WAKE_ROUNDS=2 \
  HOMEFIELD_WATCH_WAKE_BACKOFF=0 WAKE_OFFLINE_FIRST=99 fleet_watch_tick 2>&1)" || rc=$?
record "the wake offline through every round: no restore, the tick fails" "0/nonzero/yes" \
  "$(called '^restore:')/$(nonzero "$rc")/$(has "$out" 'not online after its wait rounds')"
record "...the VM the start landed still drops its dark line" "no" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && echo yes || echo no)"
# A guest that never gives its runner's identity: six reads, nothing asked of
# GitHub, and the tick's own message says which of the two waits ran out.
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0
# shellcheck disable=SC2329,SC2030  # called by wake_runner_ready; local to the subshell on purpose
out="$(load_runner_settings() { echo identity-read >>"$calls"; RS_NAME="" RS_URL="" RS_ID=""; }
  scale_wake_start homefield-1 2>&1)" || rc=$?
record "the wake cannot read the runner's identity: six reads, no poll, no restore, fails" "6/0/0/nonzero/yes" \
  "$(called '^identity-read$')/$(called '^wake-poll$')/$(called '^restore:')/$(nonzero "$rc")/$(has "$out" 'could not read its runner identity')"
# Restore the suite's always-online stub for the sections below.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { RUNNER_GH_STATUS="online"; return 0; }

# 16. A stop that exits nonzero but stopped the VM anyway (the fallback's
# flip could not be proven) still counts as dark: the dark line is written
HOMEFIELD_SCALE_ZERO=1
SCALE_STOP_RC=1
VM1_STATUS="Running"
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/routing" \
  "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
dark_landed="no"; grep -q '^homefield-1|' "$RECORDS/scale-dark" && dark_landed="yes"
record "scale-to-zero: a stop that landed despite its fallback failing is dark" "yes/no/yes" \
  "$(has "$out" 'scaled to zero')/$(has "$out" 'it stays up')/$dark_landed"
SCALE_STOP_RC=0

# 17. The dark record survives a cross-tick dark: the primary goes first,
# the secondary idles out on a later tick, and both stay wake-eligible
HOMEFIELD_SCALE_ZERO=1
FLEET_LIST="homefield-1 homefield-2"
VM1_STATUS="Running"
VM2_STATUS="Running"
ZERO_STOPPED=""
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(date +%s)" >"$RECORDS/scale"
rm -f "$RECORDS/scale-dark" "$HOMEFIELD_STATE_DIR/routing" "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "scale-to-zero: the primary stops while a secondary runs, its dark line lands" "yes/no" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)/$(grep -q '^homefield-2|' "$RECORDS/scale-dark" && echo yes || echo no)"
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "scale-to-zero: the secondary's later stop lands its dark line too" "yes/yes" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)/$(grep -q '^homefield-2|' "$RECORDS/scale-dark" && echo yes || echo no)"

# 18. The wake matches the demand's registration scope, not just the label:
# two repo-scoped VMs share the default label, and only the one whose scope
# covers the repository may start
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=""
FLEET_LIST="homefield-1 homefield-2"
VM1_STATUS="Stopped"
VM2_STATUS="Stopped"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-1|https://github.com/org/other|homefield-ci|1\n' >"$RECORDS/scale-dark"
printf 'homefield-2|https://github.com/org/repo|homefield-ci|2\n' >>"$RECORDS/scale-dark"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "wake-from-zero: the scope-matching VM starts, the same-label other does not" "0/1" \
  "$(called '^scale:start --instance homefield-1$')/$(called '^scale:start --instance homefield-2$')"

# 19. No dark VM serves the demand: the fleet stays dark and says so,
# instead of starting an unrelated VM and dropping its dark line
rm -f "$RECORDS/scale-dark"
printf 'homefield-1|https://github.com/org/other|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: no VM serves the demand, the fleet stays dark (fail safe)" "0/0/yes" \
  "$rc/$(called '^scale:start')/$(has "$out" 'no dark VM here serves')"

# 20. A dark VM wakes while another scope's VM runs (#305's own repro):
# homefield-1 (org/other) runs busy, homefield-2 (org/repo) is dark; the
# queued demand for org/repo wakes homefield-2 — the grow side cannot
# serve it (no running VM covers the repo) and must not strand it
FLEET_LIST="homefield-1 homefield-2"
VM1_STATUS="Running"
VM2_STATUS="Stopped"
JOB_RC=0
ZERO_STOPPED=""
RS_URL_1="https://github.com/org/other"
printf 'homefield-2|https://github.com/org/repo|homefield-ci|2\n' >"$RECORDS/scale-dark"
printf '%s|https://github.com/org/other|homefield-ci||%s|1\n' \
  "homefield-1" "$(date +%s)" >"$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: a dark VM wakes while another scope's VM runs" "1/yes" \
  "$(called '^scale:start --instance homefield-2$')/$(has "$out" 'from zero')"
record "wake-from-zero: the running other-scope VM is left alone" "0" \
  "$(called '^scale:start --instance homefield-1$')"

# 21. An organization runner's group must admit the demand's repository:
# two org-scoped dark VMs share the label, and only the one whose group
# covers the repo may start
RS_URL_1="https://github.com/org"
VM1_STATUS="Stopped"
JOB_RC=1
printf 'homefield-1|https://github.com/org|homefield-ci|1\n' >"$RECORDS/scale-dark"
printf 'homefield-2|https://github.com/org|homefield-ci|2\n' >>"$RECORDS/scale-dark"
SERVES_ID=1
SERVES_RC=1
SERVES_RC_OTHER=0
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "wake-from-zero: the group-matching VM starts, the excluded one does not" "0/1" \
  "$(called '^scale:start --instance homefield-1$')/$(called '^scale:start --instance homefield-2$')"

# 22. A group that cannot be asked blocks the wake (fail safe): neither
# org-scoped VM may start on an unanswerable group lookup
SERVES_RC=2
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: an unanswerable group lookup blocks the wake" "0/0/yes" \
  "$rc/$(called '^scale:start')/$(has "$out" 'no dark VM here serves')"
SERVES_ID=""
SERVES_RC=""
SERVES_RC_OTHER=""

# 23. A secondary the scaler stopped (the spare pass) is dark by its hand
# and wakes on its demand, the same as a primary
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=1
FLEET_LIST="homefield-2"
VM2_STATUS="Running"
JOB2_RC=1
ZERO_STOPPED=""
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale-primaries" "$HOMEFIELD_STATE_DIR/routing" \
  "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
fleet_watch_tick >/dev/null 2>&1 || true
record "scale-to-zero: a stopped secondary lands its dark line" "yes" \
  "$(grep -q '^homefield-2|https://github.com/org/repo|homefield-ci|2$' "$RECORDS/scale-dark" && echo yes || echo no)"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "wake-from-zero: the dark secondary wakes on its demand" "1/0" \
  "$(called '^scale:start --instance homefield-2$')/$(nonzero "$rc")"

# 24. A secondary the user stopped by hand has no dark line and stays down
VM2_STATUS="Stopped"
rm -f "$RECORDS/scale-dark"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "wake-from-zero: a hand-stopped secondary stays down" "0/0" \
  "$rc/$(called '^scale:start')"

# 25. A stop needs a usable wake identity in the record: the identity
# cannot be read through a stopped guest, so a VM stopped without one
# could never match demand again — and GitHub's listing failing at
# refresh time is exactly when the record goes without it. The tick
# defers the stop to a tick whose refresh captured the identity.
HOMEFIELD_SCALE_ZERO=1
FLEET_LIST="homefield-1"
VM1_STATUS="Running"
JOB_RC=1
ZERO_STOPPED=""
GH_ROWS_FAIL=1
printf '%s|https://github.com/org/repo|||%s|1|\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/routing" \
  "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
dark_landed="no"; grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && dark_landed="yes"
record "scale-to-zero: a stop without a recorded wake identity is deferred" \
  "0/yes/no/nonzero" \
  "$(called '^scale:stop')/$(has "$out" 'no wake identity recorded')/$dark_landed/$(nonzero "$rc")"
GH_ROWS_FAIL=""

# 26. The spare pass reads the secondary's identity before it stops it, so
# a read that fails while the VM runs defers the stop — the VM keeps
# running until its identity can be read, instead of going down
# unmatched
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=1
FLEET_LIST="homefield-2"
VM2_STATUS="Running"
ZERO_STOPPED=""
RS_READ_FAIL=1
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale-primaries" \
  "$HOMEFIELD_STATE_DIR/routing" "$HOMEFIELD_STATE_DIR/autoflip"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
dark_landed="no"; grep -q '^homefield-2|' "$RECORDS/scale-dark" 2>/dev/null && dark_landed="yes"
record "scale-to-zero: a secondary whose identity read fails keeps running" \
  "0/yes/no/nonzero" \
  "$(called '^scale:stop')/$(has "$out" 'wake identity')/$dark_landed/$(nonzero "$rc")"
RS_READ_FAIL=""

# 27. A dark record the tick cannot write must not become a stop: the
# record is the only proof the VM is dark by the scaler's hand, and a
# write that failed after the stop would leave the VM down with no wake
# eligibility — the next tick reads the stale file and treats the VM as
# hand-stopped. The write happens before the stop, and a failed write
# defers it. (The read-only state dir makes the real write fail.)
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=1
FLEET_LIST="homefield-1"
VM1_STATUS="Running"
JOB_RC=1
ZERO_STOPPED=""
printf '%s|https://github.com/org/repo|homefield-ci||%s|1|101\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/routing" \
  "$HOMEFIELD_STATE_DIR/autoflip"
chmod 555 "$RECORDS"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
chmod 755 "$RECORDS"
dark_landed="no"; grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && dark_landed="yes"
record "scale-to-zero: a dark record the tick cannot write stops nothing" \
  "0/yes/no/nonzero" \
  "$(called '^scale:stop')/$(has "$out" 'could not write')/$dark_landed/$(nonzero "$rc")"

# 28. The same for the spare pass: a secondary whose dark line cannot be
# persisted keeps running until the write lands
FLEET_LIST="homefield-2"
VM2_STATUS="Running"
ZERO_STOPPED=""
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale-primaries"
chmod 555 "$RECORDS"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
chmod 755 "$RECORDS"
dark_landed="no"; grep -q '^homefield-2|' "$RECORDS/scale-dark" 2>/dev/null && dark_landed="yes"
record "scale-to-zero: a secondary whose dark record cannot be written keeps running" \
  "0/yes/no/nonzero" \
  "$(called '^scale:stop')/$(has "$out" 'could not write')/$dark_landed/$(nonzero "$rc")"

# 29. A woken secondary gets a fresh idle clock: its stamp already
# exceeded the cooldown when it was stopped, and without the reset the
# next tick would stop it again before it can pick up a job — the same
# reset the grow side's secondary start does
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=""
FLEET_LIST="homefield-2"
VM2_STATUS="Stopped"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
  "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale"
printf 'homefield-2|https://github.com/org/repo|homefield-ci|2\n' >"$RECORDS/scale-dark"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
busy_now="$(cut -d'|' -f6 "$RECORDS/scale" 2>/dev/null || printf '0')"
record "wake-from-zero: the woken secondary's idle clock resets" "1/yes" \
  "$(called '^scale:start --instance homefield-2$')/$( [ "${busy_now:-0}" -ge "$(( $(date +%s) - 60 ))" ] && echo yes || echo no)"

# 30. A start that landed but did not prove out (the restore failed)
# still ends the wake pass: the VM is up and eligible, one VM per tick,
# and a second start could not serve the next demand any better than
# the runner that is already online — while the nonzero return keeps
# the restore failure visible
FLEET_LIST="homefield-1 homefield-2"
VM1_STATUS="Stopped"
VM2_STATUS="Stopped"
ZERO_STOPPED=""
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\nhomefield-ci org/other github.com\n' \
  >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
printf 'homefield-2|https://github.com/org/other|homefield-ci|2\n' >>"$RECORDS/scale-dark"
RESTORE_RC=1
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
RESTORE_RC=""
line1_gone="yes"; grep -q '^homefield-1|' "$RECORDS/scale-dark" 2>/dev/null && line1_gone="no"
line2_kept="no"; grep -q '^homefield-2|' "$RECORDS/scale-dark" 2>/dev/null && line2_kept="yes"
started2="$(called '^scale:start --instance homefield-2$')"
record "wake-from-zero: a start that landed but did not prove out ends the pass" \
  "1/0/nonzero/yes/yes" \
  "$(called '^scale:start --instance homefield-1$')/$started2/$(nonzero "$rc")/$line1_gone/$line2_kept"

# 31. A queued demand an idle running runner already serves wakes no dark
# VM for the same scope: the run is waiting on workflow dependencies no
# runner can help, or on a runner the idle cooldown is about to retire,
# and a dark VM started for it would idle out behind the same wait. An
# unrelated scope's dark VM still wakes, and the idle runner itself is
# left alone
# shellcheck disable=SC2034  # read by the tick
HOMEFIELD_SCALE_ZERO=""
FLEET_LIST="homefield-1 homefield-2 homefield-3"
VM1_STATUS="Running"
VM2_STATUS="Stopped"
VM3_STATUS="Stopped"
ZERO_STOPPED=""
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\nhomefield-ci2 org/other github.com\n' \
  >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-1|https://github.com/org/repo|homefield-ci||%s|1|1\n' \
  "$(date +%s)" >"$RECORDS/scale-primaries"
printf 'homefield-2|https://github.com/org/repo|homefield-ci|2\n' >"$RECORDS/scale-dark"
printf 'homefield-3|https://github.com/org/other|homefield-ci2|3\n' >>"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
line2_kept="no"; grep -q '^homefield-2|' "$RECORDS/scale-dark" 2>/dev/null && line2_kept="yes"
line3_gone="yes"; grep -q '^homefield-3|' "$RECORDS/scale-dark" 2>/dev/null && line3_gone="no"
started3="$(called '^scale:start --instance homefield-3$')"
record "wake-from-zero: an idle running runner already serving the demand wakes no dark VM for it" \
  "0/1/yes/yes/yes/0" \
  "$(called '^scale:start --instance homefield-2$')/$started3/$line2_kept/$line3_gone/$(has "$out" 'already serves')/$(nonzero "$rc")"

# 32. A partly-running fleet whose third VM's status could not be read
# wakes nothing: that VM may already be running and serving the demand —
# the same guard the fully-dark fleet applies, which the partly-running
# call used to bypass
FLEET_LIST="homefield-1 homefield-2 homefield-3"
VM1_STATUS="Running"
VM2_STATUS="Stopped"
VM3_STATUS=""
ZERO_STOPPED=""
rm -f "$RECORDS/scale-primaries"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
printf 'homefield-2|https://github.com/org/repo|homefield-ci|2\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
line2_kept="no"; grep -q '^homefield-2|' "$RECORDS/scale-dark" 2>/dev/null && line2_kept="yes"
record "wake-from-zero: an unreadable status blocks the partly-running wake too" \
  "0/yes/yes/nonzero" \
  "$(called '^scale:start')/$line2_kept/$(has "$out" 'could not ask Lima')/$(nonzero "$rc")"

# 32b. `start` exits 1 when GitHub does not list the runner online yet,
# which a fresh boot often is not (#372). The VM is up, so the wake goes on
# to its online wait and the restore; a start that left the VM down is the
# failure.
RS_URL_1="https://github.com/org/repo" RS_URL_2="https://github.com/org/repo"
FLEET_LIST="homefield-1"
VM1_STATUS="Stopped"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(START_RC=1 fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: a start that exits 1 with the VM up waits for the runner and restores" "0/1/no" \
  "$rc/$(called '^restore:https://github.com/org/repo:mac-1$')/$(has "$out" 'could not start')"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1\n' >"$RECORDS/scale-dark"
: >"$calls"
rc=0; out="$(START_FAILS=homefield-1 fleet_watch_tick 2>&1)" || rc=$?
record "wake-from-zero: a start that left the VM down fails, and the dark line stays" "nonzero/0/yes/yes" \
  "$(nonzero "$rc")/$(called '^restore:')/$(has "$out" 'could not start')/$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)"

# The same for a stopped spare the grow side starts: it counts as started,
# and its idle clock is reset, or the next tick would stop it again.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
spare_tick() {
  FLEET_LIST="homefield-1 homefield-2" VM1_STATUS="Running" VM2_STATUS="Stopped" JOB_RC=0
  rm -f "$RECORDS/scale-dark"
  printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' \
    "$(( $(date +%s) - 5000 ))" >"$RECORDS/scale"
  : >"$calls"
  rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
  JOB_RC=1
  busy_now="$(cut -d'|' -f6 "$RECORDS/scale")"
}
mkdir -p "$HOME/.lima/homefield-1"
printf 'cpus: 4\nmemory: 8GiB\n' >"$HOME/.lima/homefield-1/lima.yaml"
START_RC=1; spare_tick; START_RC=0
record "grow: a spare whose start exits 1 with the VM up is started, its idle clock reset" "0/1/yes/0" \
  "$rc/$(called '^scale:start --instance homefield-2$')/$(has "$out" 'started secondary homefield-2')/$(( $(date +%s) - busy_now ))"
START_RC=1 ON_RC=1
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { RUNNER_GH_STATUS="online"; return "${ON_RC:-0}"; }
spare_tick; START_RC=0 ON_RC=0
record "grow: a spare whose runner GitHub removed is up but fails the tick, and is not called started" "nonzero/yes/no/0" \
  "$(nonzero "$rc")/$(has "$out" 'its runner did not come online')/$(has "$out" 'started secondary')/$(( $(date +%s) - busy_now ))"
START_FAILS="homefield-2"; spare_tick; START_FAILS=""
record "grow: a spare whose start left it down is reported, its clock untouched" "nonzero/yes/5000" \
  "$(nonzero "$rc")/$(has "$out" 'it stays stopped')/$(( $(date +%s) - busy_now ))"
rm -f "$RECORDS/scale" "$RECORDS/scale-dark" "$RECORDS/scale-primaries" \
  "$HOME/.lima/homefield-1/lima.yaml"

# 32c. A dark VM nothing has wanted for days is started before GitHub removes
# its runner (#368). ON_RC is runner_on_github's answer: 0 listed, 1 gone, 2
# not asked. The stamps are the records': the primaries' last-busy field, the
# scale record's for a secondary.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { echo "on-github:$2" >>"$calls"; RUNNER_GH_STATUS="online"; return "${ON_RC:-0}"; }
days_ago() { printf '%s' "$(( $(date +%s) - $1 * 86400 ))"; }
prim() { printf '%s|https://github.com/org/repo|homefield-ci||%s||%s\n' "$1" "$2" "$3" >>"$RECORDS/scale-primaries"; }
dark() { printf '%s|https://github.com/org/repo|homefield-ci|%s\n' "$1" "$2" >>"$RECORDS/scale-dark"; }
is_dark() { grep -q "^$1|" "$RECORDS/scale-dark" 2>/dev/null && echo yes || echo no; }
# fresh: nothing queued, homefield-1 stopped, no records.
fresh() {
  rm -f "$RECORDS/scale" "$RECORDS/scale-dark" "$RECORDS/scale-primaries" "$RECORDS/scale-keepalive" \
    "$HOMEFIELD_STATE_DIR/autoflip" "$HOMEFIELD_STATE_DIR/routing"
  FLEET_LIST="homefield-1" VM1_STATUS="Stopped" VM2_STATUS="Stopped" VM3_STATUS="Stopped"
  QUEUED_SINCE="" HOSTED_SINCE="" ZERO_STOPPED="" HOMEFIELD_SCALE_ZERO=""
  : >"$calls"
}
tick() { rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?; }

fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 6)" 1; tick
record "keepalive: a VM dark for six days is started with no demand, and its line dropped" "0/1/no" \
  "$rc/$(called '^scale:start --instance homefield-1$')/$(is_dark homefield-1)"
record "...and the tick's record says why" "yes" \
  "$(has "$(cat "$RECORDS/scale-state")" 'last_action=started homefield-1 (to keep its runner registered)')"

fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 5)" 1; tick
record "keepalive: five days is not due, and GitHub is not asked" "0/0/0" \
  "$rc/$(called '^scale:start')/$(called '^on-github')"

fresh; prim homefield-1 "$(days_ago 9)" 1; tick
record "keepalive: a VM stopped by hand (no dark line) stays down" "0/0" "$rc/$(called '^scale:start')"

fresh; dark homefield-1 1; tick
record "keepalive: a dark VM with no stamp is not started, and the log says so" "0/0/yes" \
  "$rc/$(called '^scale:start')/$(has "$out" 'no record of when homefield-1 was stopped')"

fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 16)" 1; ON_RC=1; tick; ON_RC=0
record "keepalive: a runner GitHub removed is not booted; the log has the recovery, the line stays" "0/0/yes/yes/yes" \
  "$rc/$(called '^scale:start')/$(has "$out" 'no longer lists homefield-1')/$(has "$out" 'bin/homefield reset --instance homefield-1')/$(is_dark homefield-1)"

fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 7)" 1; ON_RC=2; tick; ON_RC=0
record "keepalive: GitHub not answering starts nothing and fails the tick" "nonzero/0/yes" \
  "$(nonzero "$rc")/$(called '^scale:start')/$(is_dark homefield-1)"

# One attempt an hour, whatever became of it.
: >"$calls"; tick
record "keepalive: no second attempt within the hour" "0/0/0" "$rc/$(called '^on-github')/$(called '^scale:start')"
printf '%s\n' "$(( $(date +%s) - 3600 ))" >"$RECORDS/scale-keepalive"; tick
record "...and one after it" "0/1" "$rc/$(called '^scale:start')"
fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 7)" 1
printf '%s\n' "$(( $(date +%s) + 9999 ))" >"$RECORDS/scale-keepalive"; tick
record "...a stamp from the future does not hold it off" "1" "$(called '^scale:start')"

# A secondary's stamp is the scale record's; two due VMs start one per attempt.
fresh; FLEET_LIST="homefield-1 homefield-3"
dark homefield-1 1; dark homefield-3 3; prim homefield-1 "$(days_ago 7)" 1
printf 'homefield-3|homefield-ci|github.com|https://github.com/org/repo||%s\n' "$(days_ago 7)" >"$RECORDS/scale"
tick
record "keepalive: two due VMs, one start" "1/yes" "$(called '^scale:start')/$(is_dark homefield-3)"
fresh; FLEET_LIST="homefield-1 homefield-3"
dark homefield-1 1; dark homefield-3 3; prim homefield-1 "$(days_ago 7)" 1
printf 'homefield-3|homefield-ci|github.com|https://github.com/org/repo||%s\n' "$(days_ago 7)" >"$RECORDS/scale"
START_FAILS="homefield-1"; tick; START_FAILS=""
record "keepalive: a VM that does not start does not cost the next its turn" "nonzero/yes/1/no" \
  "$(nonzero "$rc")/$(is_dark homefield-1)/$(called '^scale:start --instance homefield-3$')/$(is_dark homefield-3)"
record "...and the started secondary's idle clock is reset" "$(date +%s)" "$(cut -d'|' -f6 "$RECORDS/scale")"

EPH_VM="homefield-2"
fresh; FLEET_LIST="homefield-2"; dark homefield-2 2; prim homefield-2 "$(days_ago 9)" 2; tick
record "keepalive: an ephemeral VM an earlier version stopped is not started; its line goes, and the log says so" "0/0/0/no/yes" \
  "$rc/$(called '^scale:start')/$(called '^on-github')/$(is_dark homefield-2)/$(has "$out" 'bin/homefield start --instance homefield-2')"

# Scale-to-zero leaves an ephemeral VM up (#377): GitHub removes its runner
# after a day offline. homefield-2 is the ephemeral one.
fresh; FLEET_LIST="homefield-2" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1
printf 'homefield-2|https://github.com/org/repo|homefield-ci||%s|1|2\n' "$(days_ago 1)" >"$RECORDS/scale-primaries"; tick
record "scale-to-zero: an idle ephemeral VM is not stopped" "0/0/no" \
  "$rc/$(called '^scale:stop')/$(is_dark homefield-2)"
# Between jobs it has no registration to read: no warning, no failed tick.
fresh; FLEET_LIST="homefield-2" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1 GH_ROWS_FAIL=1
printf 'homefield-2||||%s|1|\n' "$(days_ago 1)" >"$RECORDS/scale-primaries"; tick; GH_ROWS_FAIL=""
record "...nor reported for a missing wake identity" "0/0/no" \
  "$rc/$(called '^scale:stop')/$(has "$out" 'no wake identity')"
# The rest of the fleet still scales to zero, and still wakes with it up.
fresh; FLEET_LIST="homefield-2 homefield-1" VM1_STATUS="Running" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1
for i in 1 2; do
  printf 'homefield-%s|https://github.com/org/repo|homefield-ci||%s|1|%s\n' "$i" "$(days_ago 1)" "$i"
done >"$RECORDS/scale-primaries"; tick
record "...a persistent VM beside it is" "0/1/0/yes/no" \
  "$rc/$(called '^scale:stop --instance homefield-1$')/$(called '^scale:stop --instance homefield-2$')/$(is_dark homefield-1)/$(is_dark homefield-2)"
VM1_STATUS="Stopped" JOB2_RC=0 QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
: >"$calls"; tick; JOB2_RC=1
record "...and wakes on demand while the ephemeral VM is busy" "1/no" \
  "$(called '^scale:start --instance homefield-1$')/$(is_dark homefield-1)"

# An idle ephemeral VM must not hold off the others for good: neither the
# spare for a busy VM, nor the wake of a dark one, unless its runner is
# online and serves the queued jobs. homefield-1 is busy, homefield-3 is its
# stopped spare.
busy_beside_eph() {
  fresh; FLEET_LIST="homefield-1 homefield-2 homefield-3"
  VM1_STATUS="Running" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1
  JOB_RC=0 JOB2_RC=1 QUEUED_SINCE="$(( $(date +%s) - 1000 ))" RS_URL_2="https://github.com/org/$1"
  printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
  printf 'homefield-3|homefield-ci|github.com|https://github.com/org/repo||%s\n' "$(days_ago 1)" >"$RECORDS/scale"
}
mkdir -p "$HOME/.lima/homefield-1"
printf 'cpus: 4\nmemory: 8GiB\n' >"$HOME/.lima/homefield-1/lima.yaml"
busy_beside_eph other; tick
record "an idle ephemeral VM for another repository does not hold off a spare" "1" "$(called '^scale:start --instance homefield-3$')"
busy_beside_eph repo; tick
record "...one online for the same jobs does" "0" "$(called '^scale:')"
busy_beside_eph repo; JOB_RC=1 HOMEFIELD_SCALE_IDLE=999999999; tick; unset HOMEFIELD_SCALE_IDLE
record "...and so does an idle persistent VM" "0" "$(called '^scale:')"
rm -f "$HOME/.lima/homefield-1/lima.yaml"
JOB_RC=1
# wake_beside_eph <runner_on_github's rc> <status>
wake_beside_eph() {
  fresh; FLEET_LIST="homefield-1 homefield-2" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1 RS_URL_2="https://github.com/org/repo"
  dark homefield-1 1; prim homefield-1 "$(days_ago 1)" 1; prim homefield-2 "$(days_ago 1)" 2
  printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
  QUEUED_SINCE="$(( $(date +%s) - 1000 ))" EPH_GH_RC="$1" EPH_GH_ST="$2"
  GH_ROWS='2\tmac-1\tonline\thomefield-ci'
  # shellcheck disable=SC2329  # stub: the code under test calls it by name
  out="$(runner_on_github() {
    RUNNER_GH_STATUS="online"
    [ "$2" != 2 ] || { RUNNER_GH_STATUS="$EPH_GH_ST"; return "$EPH_GH_RC"; }
  }; fleet_watch_tick 2>&1)" || :
  GH_ROWS=""
  called '^scale:start --instance homefield-1$'
}
record "a dark VM wakes past an idle ephemeral one whose runner GitHub removed" "1" "$(wake_beside_eph 1 "")"
record "...or lists as offline" "1" "$(wake_beside_eph 0 offline)"
record "...but not when it is online, or GitHub does not answer" "0/0" "$(wake_beside_eph 0 online)/$(wake_beside_eph 2 "")"
EPH_VM=""

# A VM an auto-update skipped is upgraded before it is stopped for being idle
# (#379): once, by the mark, whatever becomes of it.
tool_version() { printf 'v0.2.0 bbb'; }
# shellcheck disable=SC2329  # stub: the code under test calls it by name
registered() { return "${REG_RC:-0}"; }
mark() { printf '%s\n' "${2:-v0.2.0 bbb}" >"$HOMEFIELD_STATE_DIR/$1.catch-up"; }
marked() { [ -f "$HOMEFIELD_STATE_DIR/$1.catch-up" ] && echo yes || echo no; }
two_idle() {
  fresh; FLEET_LIST="homefield-1 homefield-2" VM1_STATUS="Running" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=1
  for i in 1 2; do
    printf 'homefield-%s|https://github.com/org/repo|homefield-ci||%s|1|%s\n' "$i" "$(days_ago 1)" "$i"
  done >"$RECORDS/scale-primaries"
}
two_idle; mark homefield-1; tick
record "catch-up: the idle VM that is behind is upgraded, not stopped; the other one is stopped" "0/1/0/1/no" \
  "$rc/$(called '^scale:upgrade --instance homefield-1$')/$(called '^scale:stop --instance homefield-1$')/$(called '^scale:stop --instance homefield-2$')/$(marked homefield-1)"
: >"$calls"; tick
record "...and the next tick stops it" "0/1" "$(called '^scale:upgrade')/$(called '^scale:stop --instance homefield-1$')"
two_idle; mark homefield-1; mark homefield-2; tick
record "...two behind: one upgrade a tick, both stay up" "1/0/yes" "$(called '^scale:upgrade')/$(called '^scale:stop')/$(marked homefield-2)"
rm -f "$HOMEFIELD_STATE_DIR"/*.catch-up
two_idle; mark homefield-1; UPGRADE_RC=1; tick; UPGRADE_RC=0
record "...a failed upgrade fails the tick and leaves no mark, so it is not repeated" "nonzero/yes/no" \
  "$(nonzero "$rc")/$(has "$out" 'could not upgrade homefield-1')/$(marked homefield-1)"
: >"$calls"; tick
record "...and the VM is stopped after it" "0/1" "$(called '^scale:upgrade')/$(called '^scale:stop --instance homefield-1$')"
# The agent kills a tick when the Mac goes to sleep: nothing after the upgrade
# runs. The next tick finishes it, once.
# killed_tick: a tick whose upgrade never comes back.
killed_tick() {
  # shellcheck disable=SC2329  # stub: the code under test calls it by name
  ( scale_exec() { [ "$1" = upgrade ] || return 0; echo "killed:$*" >>"$calls"; exit 137; }; fleet_watch_tick ) >/dev/null 2>&1 || true
}
two_idle; mark homefield-1
killed_tick
record "...one killed part-way leaves the VM marked" "1/yes" "$(called '^killed:upgrade --instance homefield-1$')/$(marked homefield-1)"
: >"$calls"; tick
record "...and the next tick upgrades it again instead of stopping it" "1/0/no" \
  "$(called '^scale:upgrade --instance homefield-1$')/$(called '^scale:stop --instance homefield-1$')/$(marked homefield-1)"
two_idle; mark homefield-1; echo retry >>"$HOMEFIELD_STATE_DIR/homefield-1.catch-up"
killed_tick
record "...a second kill is the last attempt" "1/no" "$(called '^killed:upgrade --instance homefield-1$')/$(marked homefield-1)"
two_idle; mark homefield-1
# shellcheck disable=SC2329  # stub: the code under test calls it by name
out="$(vm_status_of() { echo Stopped; }; scale_catch_up homefield-1 2>&1)"
record "...a VM stopped while the tick ran is not started" "0/yes" "$(called '^scale:')/$(marked homefield-1)"
two_idle; mark homefield-1; REG_RC=1; tick; REG_RC=0
record "...one without a runner is not upgraded, and loses the mark" "0/0/no" "$rc/$(called '^scale:upgrade')/$(marked homefield-1)"
rm -f "$HOMEFIELD_STATE_DIR"/*.catch-up
two_idle; mark homefield-1 'v0.1.0 aaa'; tick
record "...a mark left for another version is not acted on" "0/1" "$(called '^scale:upgrade')/$(called '^scale:stop --instance homefield-1$')"
two_idle; mark homefield-1; TOOL_VM='v0.2.0 bbb'; tick; TOOL_VM=""
record "...nor one for a VM upgraded since" "0/1" "$(called '^scale:upgrade')/$(called '^scale:stop --instance homefield-1$')"
rm -f "$HOMEFIELD_STATE_DIR"/*.catch-up
two_idle; tick
record "...nor is a VM that is behind without a mark (auto-update is not on)" "0/2" "$(called '^scale:upgrade')/$(called '^scale:stop')"
# A secondary, with scale-to-zero off.
fresh; FLEET_LIST="homefield-2" VM2_STATUS="Running" HOMEFIELD_SCALE_ZERO=""
printf 'homefield-2|homefield-ci|github.com|https://github.com/org/repo||%s\n' "$(days_ago 1)" >"$RECORDS/scale"
mark homefield-2; tick
record "...a secondary too" "0/1/0" "$rc/$(called '^scale:upgrade --instance homefield-2$')/$(called '^scale:stop')"
: >"$calls"; tick
record "...which the next tick stops" "1" "$(called '^scale:stop --instance homefield-2$')"

# With demand in the same tick: one start, the demand's.
fresh; FLEET_LIST="homefield-1 homefield-3"
dark homefield-1 1; dark homefield-3 3; prim homefield-1 "$(days_ago 1)" 1; prim homefield-3 "$(days_ago 9)" 3
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"; tick
record "keepalive: a demand start in the tick is the only one" "1/1" \
  "$(called '^scale:start --instance homefield-1$')/$(called '^scale:start')"
# A demand side that cannot read GitHub's runs does not hold it off for good.
fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 7)" 1
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/autoflip"
# shellcheck disable=SC2329  # stub: the code under test calls it by name
out="$(hosted_activity_since() { return 1; }; fleet_watch_tick 2>&1)" || :
record "keepalive: runs even when the wake side could not read a repository" "yes/1" \
  "$(has "$out" 'could not read the runs of org/repo')/$(called '^scale:start --instance homefield-1$')"
fresh; FLEET_LIST="homefield-1 homefield-3"; VM3_STATUS=""
dark homefield-1 1; prim homefield-1 "$(days_ago 7)" 1; tick
record "keepalive: a VM whose status cannot be read holds it off" "0" "$(called '^scale:start')"

# The clock starts at the stop, not at the last job: a VM that idled for a
# week (the Mac was asleep) is stopped, not stopped and started again.
fresh; VM1_STATUS="Running" HOMEFIELD_SCALE_ZERO=1
printf 'homefield-1|https://github.com/org/repo|homefield-ci||%s|1|1\n' "$(days_ago 7)" >"$RECORDS/scale-primaries"; tick
record "keepalive: a VM stopped after a week idle starts its clock at the stop" "1/0/$(date +%s)" \
  "$(called '^scale:stop')/$(called '^scale:start')/$(cut -d'|' -f5 "$RECORDS/scale-primaries")"
fresh; FLEET_LIST="homefield-3"; VM3_STATUS="Running"
printf 'homefield-3|homefield-ci|github.com|https://github.com/org/repo||%s\n' "$(days_ago 7)" >"$RECORDS/scale"
HOMEFIELD_SCALE_ZERO=1; tick
record "...a secondary's too" "1/0/$(date +%s)" \
  "$(called '^scale:stop')/$(called '^scale:start')/$(cut -d'|' -f6 "$RECORDS/scale")"

# A runner GitHub does not list online at the stop has not reconnected: the
# older stamp stands, and a later tick, not this one, starts the VM again.
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { RUNNER_GH_STATUS="offline"; return 0; }
fresh; VM1_STATUS="Running" HOMEFIELD_SCALE_ZERO=1; old="$(days_ago 7)"
printf 'homefield-1|https://github.com/org/repo|homefield-ci||%s|1|1\n' "$old" >"$RECORDS/scale-primaries"; tick
record "keepalive: a runner still offline at the stop keeps the older clock" "1/0/$old" \
  "$(called '^scale:stop')/$(called '^scale:start')/$(cut -d'|' -f5 "$RECORDS/scale-primaries")"
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { RUNNER_GH_STATUS="online"; return 0; }
: >"$calls"; ZERO_STOPPED="homefield-1"; tick
record "...so the next tick starts it" "1" "$(called '^scale:start --instance homefield-1$')"

# A VM whose runner was deregistered on purpose (uninstall --keep-vm) loses
# its recorded identity: it is not stopped into a wake that cannot work.
fresh; VM1_STATUS="Running" HOMEFIELD_SCALE_ZERO=1 RS_READ_FAIL=1
printf 'homefield-1|https://github.com/org/repo|homefield-ci||%s|1|1\n' "$(days_ago 1)" >"$RECORDS/scale-primaries"
cp "$RECORDS/scale-primaries" "$TMP/prim"
# shellcheck disable=SC2329  # stub: the code under test calls it by name
out="$(registered() { return 1; }; fleet_watch_tick 2>&1)" || :
record "an unregistered VM: identity dropped, no dark line" "homefield-1|||/no" \
  "$(cut -d'|' -f1-4 "$RECORDS/scale-primaries")/$(is_dark homefield-1)"
cp "$TMP/prim" "$RECORDS/scale-primaries"
# shellcheck disable=SC2329  # stub: the code under test calls it by name
out="$(registered() { return 2; }; job_running() { return 0; }; fleet_watch_tick 2>&1)" || :
record "...a VM that cannot be asked keeps it" "homefield-1|https://github.com/org/repo|homefield-ci|" \
  "$(cut -d'|' -f1-4 "$RECORDS/scale-primaries")"
RS_READ_FAIL=""

# The owner stops a VM that is already dark: its line goes, the others stay.
fresh; dark homefield-1 1; dark homefield-3 3
scale_dark_forget homefield-1
record "dark forget: only that VM's line goes" "no/yes" "$(is_dark homefield-1)/$(is_dark homefield-3)"
HOMEFIELD_SCALE_INSTALL=1 scale_dark_forget homefield-3
record "...not for the scaler's own stop" "yes" "$(is_dark homefield-3)"
rc=0
# shellcheck disable=SC2329  # stub: the code under test calls it by name
(scale_tick_lock_acquire() { return 1; }; HOMEFIELD_SCALE_PRUNE_WAIT=1 scale_dark_forget homefield-3) || rc=$?
record "...a lock that stays held is reported" "1/yes" "$rc/$(is_dark homefield-3)"

# What status and diagnose read.
fresh; dark homefield-1 1; prim homefield-1 "$(days_ago 9)" 1
INSTANCE="homefield-1"
record "dark lookup: the recorded url, id and days" "0/https://github.com/org/repo/1/9" \
  "$(r=0; scale_dark_lookup homefield-1 || r=$?; echo "$r/$DARK_HIT_URL/$DARK_HIT_ID/$DARK_HIT_DAYS")"
record "...none for a VM the scaler did not stop" "1" "$(r=0; scale_dark_lookup homefield-3 || r=$?; echo "$r")"
fresh; unset VM3_STATUS
# shellcheck disable=SC2329  # stub: the code under test calls it by name
runner_on_github() { RUNNER_GH_STATUS="online"; return 0; }

# 33. hosted_activity_since counts a run only when the consumer's routing
# expression would have sent it to the local runner (#315): the record's
# option fields (events, dependabot, mode) filter the run's own metadata —
# event, actor, head branch, head repository. A scheduled workflow, a
# Dependabot PR or a fork PR can never take the runner, and reading one as
# demand would wake a dark VM on a schedule instead of on work; a run
# listed queued forever with no jobs behind it is not demand either.
# The suite stubbed the function above; re-source the real one. The gh
# stub applies the call's --jq to the canned JSON with the system jq, so
# the filter itself is what is under test.
# shellcheck source=bin/lib/scaler.sh
. "$ROOT/bin/lib/scaler.sh"
GH_MODE="hosted-activity"
JOBS="$TMP/gh-jobs"
mkdir -p "$JOBS"
# The queued page: every kind of run the filter must tell apart. 1001 is a
# Dependabot PR (actor and branch), 1002 a scheduled workflow, 1003 a fork
# PR, 1004 the only run the defaults count, 1005 a same-repo PR with no
# active jobs behind it (the zombie shape #312 fixed), 1006 a push.
cat > "$TMP/gh-runs-queued.json" <<'EOF'
{"total_count":6,"workflow_runs":[
  {"id":1001,"created_at":"2026-11-11T19:30:00Z","event":"pull_request","actor":{"login":"dependabot[bot]"},"head_branch":"dependabot/npm_and_yarn/jest-dom","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1002,"created_at":"2026-11-11T21:00:00Z","event":"schedule","actor":{"login":"tom-bot-for-rana[bot]"},"head_branch":"main","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1003,"created_at":"2026-11-11T19:00:00Z","event":"pull_request","actor":{"login":"bob"},"head_branch":"patch","head_repository":{"full_name":"fork/other"},"repository":{"full_name":"org/repo"}},
  {"id":1004,"created_at":"2026-11-11T20:30:50Z","event":"pull_request","actor":{"login":"alice"},"head_branch":"feature/x","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1005,"created_at":"2026-11-10T10:00:00Z","event":"pull_request","actor":{"login":"alice"},"head_branch":"feature/zombie","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1006,"created_at":"2026-11-11T18:00:00Z","event":"push","actor":{"login":"alice"},"head_branch":"main","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}}
]}
EOF
cat > "$TMP/gh-runs-progress.json" <<'EOF'
{"total_count":0,"workflow_runs":[]}
EOF
for n in 1001 1002 1003 1004 1006; do
  printf '{"total_count":1,"jobs":[{"id":5%03d,"status":"queued"}]}\n' "$n" >"$JOBS/$n.json"
done
printf '{"total_count":1,"jobs":[{"id":505,"status":"completed"}]}\n' >"$JOBS/1005.json"
export GH_MODE
export GH_RUNS_QUEUED_JSON="$TMP/gh-runs-queued.json"
export GH_RUNS_PROGRESS_JSON="$TMP/gh-runs-progress.json"
export GH_JOBS_DIR="$JOBS"
export GH_RUNS_FAIL GH_JOBS_FAIL

# The guard's defaults, recorded explicitly, count only the same-repo,
# non-Dependabot pull_request run with active jobs: the Dependabot PR
# (1001), the schedule (1002), the fork PR (1003), the jobless zombie
# (1005) and the push (1006) all stay out, and any one of them counting
# would show up as an earlier timestamp than 1004's.
since="$(hosted_activity_since org/repo github.com pull_request hosted guards)"
record "hosted-activity: the guard's defaults count only the routable run" \
  "$(iso_to_epoch '2026-11-11T20:30:50Z')" "$since"

# No profile (the 2-arg call a legacy three-field record produces) stays
# permissive: every active run counts, the demand model the scaler had
# before #315. The earliest active run is the push (1006); the schedule
# and the Dependabot PR count too, and the jobless zombie (1005) still
# does not.
since="$(hosted_activity_since org/repo github.com)"
record "hosted-activity: an unknown profile counts every active run" \
  "$(iso_to_epoch '2026-11-11T18:00:00Z')" "$since"

since="$(hosted_activity_since org/repo github.com push,pull_request hosted guards)"
record "hosted-activity: a record naming push counts the push run too" \
  "$(iso_to_epoch '2026-11-11T18:00:00Z')" "$since"

# The guards apply to every named event, not just the last: `and` binds
# tighter than `or` in jq, so an unparenthesized disjunction would count a
# Dependabot or fork pull request when the record names two events. 1003
# (fork) and 1001 (Dependabot) must stay out of a push,pull_request record
# — and they sit earlier than the push run, so a filter that counts either
# answers an earlier timestamp than the right one. The branch exclusion
# is pull-request-only (the guard checks github.head_ref, which GitHub
# defines only for pull_request events), so 1007 — a human pushing to a
# dependabot/ branch — counts, and it sits earlier than the rest.
cat > "$TMP/gh-runs-queued.json" <<'EOF'
{"total_count":4,"workflow_runs":[
  {"id":1001,"created_at":"2026-11-11T17:30:00Z","event":"pull_request","actor":{"login":"dependabot[bot]"},"head_branch":"dependabot/npm_and_yarn/jest-dom","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1003,"created_at":"2026-11-11T17:00:00Z","event":"pull_request","actor":{"login":"bob"},"head_branch":"patch","head_repository":{"full_name":"fork/other"},"repository":{"full_name":"org/repo"}},
  {"id":1006,"created_at":"2026-11-11T18:00:00Z","event":"push","actor":{"login":"alice"},"head_branch":"main","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1007,"created_at":"2026-11-11T17:15:00Z","event":"push","actor":{"login":"alice"},"head_branch":"dependabot/npm_and_yarn/manual","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}}
]}
EOF
printf '{"total_count":1,"jobs":[{"id":5007,"status":"queued"}]}\n' >"$JOBS/1007.json"
since="$(hosted_activity_since org/repo github.com push,pull_request hosted guards)"
record "hosted-activity: the guards hold across a multi-event record" \
  "$(iso_to_epoch '2026-11-11T17:15:00Z')" "$since"

# The full fixture again for the remaining profiles.
cat > "$TMP/gh-runs-queued.json" <<'EOF'
{"total_count":6,"workflow_runs":[
  {"id":1001,"created_at":"2026-11-11T19:30:00Z","event":"pull_request","actor":{"login":"dependabot[bot]"},"head_branch":"dependabot/npm_and_yarn/jest-dom","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1002,"created_at":"2026-11-11T21:00:00Z","event":"schedule","actor":{"login":"tom-bot-for-rana[bot]"},"head_branch":"main","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1003,"created_at":"2026-11-11T19:00:00Z","event":"pull_request","actor":{"login":"bob"},"head_branch":"patch","head_repository":{"full_name":"fork/other"},"repository":{"full_name":"org/repo"}},
  {"id":1004,"created_at":"2026-11-11T20:30:50Z","event":"pull_request","actor":{"login":"alice"},"head_branch":"feature/x","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1005,"created_at":"2026-11-10T10:00:00Z","event":"pull_request","actor":{"login":"alice"},"head_branch":"feature/zombie","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}},
  {"id":1006,"created_at":"2026-11-11T18:00:00Z","event":"push","actor":{"login":"alice"},"head_branch":"main","head_repository":{"full_name":"org/repo"},"repository":{"full_name":"org/repo"}}
]}
EOF

since="$(hosted_activity_since org/repo github.com pull_request local guards)"
record "hosted-activity: a dependabot=local record counts the Dependabot run" \
  "$(iso_to_epoch '2026-11-11T19:30:00Z')" "$since"

since="$(hosted_activity_since org/repo github.com pull_request hosted simple)"
record "hosted-activity: a simple-mode record counts every active run" \
  "$(iso_to_epoch '2026-11-11T18:00:00Z')" "$since"

record "hosted-activity: an event nothing runs is no demand" "0" \
  "$(hosted_activity_since org/repo github.com workflow_dispatch hosted guards | wc -l | tr -d ' ')"

GH_RUNS_FAIL=1
record "hosted-activity: an unreadable runs list fails safe" "1" \
  "$(hosted_activity_since org/repo github.com pull_request hosted guards >/dev/null 2>&1; echo $?)"
GH_RUNS_FAIL=""
GH_JOBS_FAIL=1
record "hosted-activity: an unreadable jobs list fails safe" "1" \
  "$(hosted_activity_since org/repo github.com pull_request hosted guards >/dev/null 2>&1; echo $?)"
unset GH_MODE GH_RUNS_QUEUED_JSON GH_RUNS_PROGRESS_JSON GH_JOBS_DIR GH_RUNS_FAIL GH_JOBS_FAIL

# scale_records_prune (#331): an uninstall or reset of a VM that is gone
# drops its lines from the scaler's records — a dark line left behind is a
# wake request for a VM that no longer exists, and it holds the route
# watcher agent installed (route_watcher_needed counts it).
printf 'homefield-1|https://github.com/org/repo|homefield-ci||123|1\n' >"$RECORDS/scale"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|1|123|up|7\n' >"$RECORDS/scale-primaries"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >"$RECORDS/scale-dark"
scale_records_prune homefield-1
record "prune: the removed VM's lines go from all three records" "no/no/no" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale" && echo yes || echo no)/$(grep -q '^homefield-1|' "$RECORDS/scale-primaries" && echo yes || echo no)/$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)"
printf 'homefield-2|https://github.com/org/other|homefield-ci||456|1\n' >"$RECORDS/scale"
printf 'homefield-2|https://github.com/org/other|homefield-ci|1|456|up|8\n' >"$RECORDS/scale-primaries"
printf 'homefield-2|https://github.com/org/other|homefield-ci|8\n' >"$RECORDS/scale-dark"
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >>"$RECORDS/scale-dark"
scale_records_prune homefield-1
record "prune: another VM's lines survive in all three records" "yes/yes/yes" \
  "$(grep -q '^homefield-2|' "$RECORDS/scale" && echo yes || echo no)/$(grep -q '^homefield-2|' "$RECORDS/scale-primaries" && echo yes || echo no)/$(grep -q '^homefield-2|' "$RECORDS/scale-dark" && echo yes || echo no)"
record "prune: the removed VM's dark line goes, the other's stays" "no/yes" \
  "$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)/$(grep -q '^homefield-2|' "$RECORDS/scale-dark" && echo yes || echo no)"
record "prune: a VM with no lines is a no-op" "0" "$(scale_records_prune homefield-9 >/dev/null; echo $?)"
# The prune writes the records whole, the way the tick does: it takes the
# scaler's lock, and a tick holding it makes the prune stand down rather
# than write its older snapshot over a line the tick just recorded (a dark
# line lost is a VM never woken). The lock owner is a process whose command
# line is the tick's — the acquire checks the command line, not just the
# pid, so a plain sleep would be read as a recycled pid and stolen.
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >"$RECORDS/scale-dark"
mkdir -p "$RECORDS/scale.lock"
bash -c "exec -a '$ROOT/bin/homefield fleet watch --max-ticks 1' sleep 30" &
LOCKPID=$!
printf '%s\n' "$LOCKPID" >"$RECORDS/scale.lock/pid"
prune_rc=0
HOMEFIELD_SCALE_PRUNE_WAIT=2 scale_records_prune homefield-1 >/dev/null 2>&1 || prune_rc=$?
record "prune: a live tick's lock makes it stand down, records untouched" "2/yes/yes" \
  "$prune_rc/$([ -s "$RECORDS/scale-dark" ] && echo yes || echo no)/$([ -d "$RECORDS/scale.lock" ] && echo yes || echo no)"
kill "$LOCKPID" 2>/dev/null || :
wait "$LOCKPID" 2>/dev/null || :
rm -rf "$RECORDS/scale.lock"
# A live pid that is not a tick — the number was recycled onto an unrelated
# process after a killed tick left the lock behind — must not stand the
# scaler down for as long as that process lives: the lock is stolen.
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >"$RECORDS/scale-dark"
mkdir -p "$RECORDS/scale.lock"
sleep 30 &
LOCKPID=$!
printf '%s\n' "$LOCKPID" >"$RECORDS/scale.lock/pid"
prune_rc=0
scale_records_prune homefield-1 >/dev/null 2>&1 || prune_rc=$?
record "prune: a recycled pid's lock is stolen, the prune lands" "0/no/no" \
  "$prune_rc/$([ -s "$RECORDS/scale-dark" ] && echo yes || echo no)/$([ -d "$RECORDS/scale.lock" ] && echo yes || echo no)"
kill "$LOCKPID" 2>/dev/null || :
wait "$LOCKPID" 2>/dev/null || :
rm -rf "$RECORDS/scale.lock"
# The lock is not the tick's alone: update holds it for its whole apply,
# and the uninstall/reset prune holds it while it rewrites the records —
# so a contender stands down for any live homefield command. A narrower
# match would let a tick steal the lock from a live update mid-apply, the
# interleaving the lock exists to prevent (#330).
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >"$RECORDS/scale-dark"
mkdir -p "$RECORDS/scale.lock"
bash -c "exec -a '$ROOT/bin/homefield update' sleep 30" &
LOCKPID=$!
printf '%s\n' "$LOCKPID" >"$RECORDS/scale.lock/pid"
prune_rc=0
HOMEFIELD_SCALE_PRUNE_WAIT=2 scale_records_prune homefield-1 >/dev/null 2>&1 || prune_rc=$?
record "prune: a live update's lock makes it stand down too" "2/yes/yes" \
  "$prune_rc/$([ -s "$RECORDS/scale-dark" ] && echo yes || echo no)/$([ -d "$RECORDS/scale.lock" ] && echo yes || echo no)"
kill "$LOCKPID" 2>/dev/null || :
wait "$LOCKPID" 2>/dev/null || :
rm -rf "$RECORDS/scale.lock"
prune_rc=0
scale_records_prune homefield-1 >/dev/null 2>&1 || prune_rc=$?
record "prune: with the lock free it prunes and releases the lock" "0/no/no" \
  "$prune_rc/$([ -s "$RECORDS/scale-dark" ] && echo yes || echo no)/$([ -d "$RECORDS/scale.lock" ] && echo yes || echo no)"
rm -f "$RECORDS/scale" "$RECORDS/scale-primaries" "$RECORDS/scale-dark"

# route_watcher_needed (#331): the excluded instance's dark line does not
# count, the way its state file does not — the agent must go with the last
# VM even when the scaler put that VM dark.
printf 'homefield-1|https://github.com/org/repo|homefield-ci|7\n' >"$RECORDS/scale-dark"
record "needed: a dark line holds the agent" "0" "$(route_watcher_needed >/dev/null; echo $?)"
record "needed: the excluded dark VM's own line does not count" "1" "$(route_watcher_needed homefield-1 >/dev/null; echo $?)"
printf 'homefield-2|https://github.com/org/other|homefield-ci|8\n' >>"$RECORDS/scale-dark"
record "needed: another dark VM holds the agent through the exclusion" "0" "$(route_watcher_needed homefield-1 >/dev/null; echo $?)"
rm -f "$RECORDS/scale-dark"
printf 'auto_route=1\n' >"$HOMEFIELD_STATE_DIR/homefield-1.state"
record "needed: an auto_route state file holds the agent" "0" "$(route_watcher_needed >/dev/null; echo $?)"
record "needed: the excluded instance's state file does not count" "1" "$(route_watcher_needed homefield-1 >/dev/null; echo $?)"
rm -f "$HOMEFIELD_STATE_DIR/homefield-1.state"

# ── vm_size: the stored lima.yaml's quoting and trailing comments ──
# Lima keeps the user yaml's quotes and comments in the config it stores,
# so a quoted size with a note must read as the size, not refuse the tick.
mkdir -p "$HOME/.lima/quoted-vm"
printf 'cpus: 4\nmemory: "8GiB" # the build VM\n' >"$HOME/.lima/quoted-vm/lima.yaml"
record "vm_size: a quoted memory with a trailing comment reads as the size" "4/8GiB" \
  "$(vm_size quoted-vm | tr ' ' '/')"
printf "cpus: '2'\nmemory: '4GiB'\n" >"$HOME/.lima/quoted-vm/lima.yaml"
record "vm_size: single-quoted values read as the size" "2/4GiB" \
  "$(vm_size quoted-vm | tr ' ' '/')"
printf 'cpus: 6\nmemory: 5GiB\n' >"$HOME/.lima/quoted-vm/lima.yaml"
record "vm_size: plain values read unchanged" "6/5GiB" \
  "$(vm_size quoted-vm | tr ' ' '/')"
printf 'cpus: many\nmemory: 5GiB\n' >"$HOME/.lima/quoted-vm/lima.yaml"
record "vm_size: a non-numeric cpus still refuses" "1" \
  "$(vm_size quoted-vm >/dev/null 2>&1; echo $?)"
rm -rf "$HOME/.lima/quoted-vm"

# ── the tick's own stops are not woken in the same tick ──
# The stop proved the VM idle (no job for the whole cooldown), so the
# wake's demand lookups would answer nothing and only burn GitHub's API;
# the next tick reads the fleet dark and wakes on real demand (#305).
# The hosted-activity section above re-sourced scaler.sh for its real
# filter, which brought the real scale_exec, queued_wait_since and
# hosted_activity_since back: the subprocess would run the real tool
# against the stub limactl and stop nothing, and the demand lookups would
# ask the gh stub for pages it does not answer.
scale_exec() {
  printf '%s\n' "scale:$*" >>"$calls"
  case "$1 $2" in
    "stop --instance")
      ZERO_STOPPED="$ZERO_STOPPED ${3:-}"
      return "${SCALE_STOP_RC:-0}"
      ;;
  esac
  return 0
}
queued_wait_since() { [ -n "$QUEUED_SINCE" ] && printf '%s\n' "$QUEUED_SINCE"; return 0; }
hosted_activity_since() { [ -n "$HOSTED_SINCE" ] && printf '%s\n' "$HOSTED_SINCE"; return 0; }
HOMEFIELD_SCALE_ZERO=1
VM1_STATUS="Running"
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/autoflip"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/routing"
HOSTED_SINCE="$(( $(date +%s) - 5 ))"
QUEUED_SINCE=""
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "scale-to-zero: the tick's own stop happens" "1/yes" \
  "$(called '^scale:stop --instance homefield-1$')/$(grep -q '^homefield-1|' "$RECORDS/scale-dark" && echo yes || echo no)"
record "...and is not woken in the same tick" "0/0" \
  "$(called '^hosted-activity:')/$(called '^scale:start')"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$HOMEFIELD_STATE_DIR/autoflip"

# ── the spare's name check: GitHub's runner list, the runner's name ──
# A VM named $cand registers as <this Mac>-<cand> (default_name), and
# GitHub compares runner names ignoring case, so the list is asked about
# that name, that way — a stale registration that differs only in case
# must skip the name, or the install dies after the VM is built.
HOMEFIELD_SCALE_ZERO=""
ZERO_STOPPED=""
VM1_STATUS="Running"
JOB_RC=0
FLEET_LIST="homefield-1"
RS_URL_1="https://github.com/org/repo"
QUEUED_SINCE="$(( $(date +%s) - 1000 ))"
HOSTED_SINCE=""
mkdir -p "$HOME/.lima/homefield-1"
printf 'cpus: 4\nmemory: 8GiB\n' >"$HOME/.lima/homefield-1/lima.yaml"
printf 'homefield-ci org/repo github.com\n' >"$HOMEFIELD_STATE_DIR/routing"
printf '%s|https://github.com/org/repo|homefield-ci||%s|1\n' \
  "homefield-1" "$(( $(date +%s) - 1000 ))" >"$RECORDS/scale-primaries"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale"
: >"$calls"
rc=0; out="$( { set -x; fleet_watch_tick; } 2>&1 )" || rc=$?
record "grow: a free name creates the spare under it" "1/0" \
  "$(called '^scale:install --instance homefield-1-scale ')/$(called 'homefield-1-scale2')"
record "grow: the spare is installed like the primary" "1/1" \
  "$(called 'scale:install --instance homefield-1-scale --url https://github.com/org/repo --label homefield-ci')/$(called '--cpus 4 --memory 8')"

GH_ROWS='1\tmac-1\tonline\tself-hosted,linux,arm64,homefield-ci\n2\tTEST-MAC-HOMEFIELD-1-SCALE\toffline\tself-hosted,linux,arm64,homefield-ci'
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "grow: a stale registration in another case skips the name" "0/1" \
  "$(called '^scale:install --instance homefield-1-scale ')/$(called 'scale:install --instance homefield-1-scale2 ')"

GH_ROWS='1\tmac-1\tonline\tself-hosted,linux,arm64,homefield-ci\n2\ttest-mac-homefield-1-scale\toffline\tself-hosted,linux,arm64,homefield-ci'
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "grow: a stale registration in the same case skips the name too" "0/1" \
  "$(called '^scale:install --instance homefield-1-scale ')/$(called 'scale:install --instance homefield-1-scale2 ')"

# ── the spare carries the primary's recorded presets ──
# install records the presets a VM's provision.d got; the scaler passes
# them again when the primary's hooks are exactly what those presets
# ship, and refuses a hook they do not explain (a user hook, or a preset
# that changed since install).
GUEST_LS=$'50-awscli.sh\n60-nodejs.sh'
GUEST_CKSUMS="$(cksum "$ROOT"/vm/presets/hosted/*.sh)"
STATE_PRESETS="hosted"
GH_ROWS=""
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "grow: the spare is created with the primary's presets" "1" \
  "$(called 'scale:install --instance homefield-1-scale .*--preset hosted')"

# Two recorded presets: the record is one space-separated line, and the
# spare gets both --preset flags in the record's order.
GUEST_LS=$'50-awscli.sh\n60-nodejs.sh\n70-buildx-rosetta.sh'
GUEST_CKSUMS="$(cksum "$ROOT"/vm/presets/hosted/*.sh "$ROOT"/vm/presets/buildx-rosetta/*.sh)"
STATE_PRESETS="hosted buildx-rosetta"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; fleet_watch_tick >/dev/null 2>&1 || rc=$?
record "grow: two recorded presets are both passed, in the record's order" "1" \
  "$(called 'scale:install --instance homefield-1-scale .*--preset hosted --preset buildx-rosetta')"

# A hook edited in place keeps its name, so the name checks pass — but
# the spare would be staged from the shipped hook, and jobs would pass on
# the primary and fail on the spare (or the reverse). The checksums are
# compared, and a mismatch refuses the create.
GUEST_LS=$'50-awscli.sh\n60-nodejs.sh'
GUEST_CKSUMS="999999999 100 /etc/homefield/provision.d/60-nodejs.sh"
STATE_PRESETS="hosted"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: a hook edited in place refuses the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'byte for byte')"

GUEST_LS=$'50-awscli.sh\n60-nodejs.sh'
GUEST_CKSUMS=""
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: hook checksums the guest cannot answer refuse the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'byte for byte')"

GUEST_LS=$'50-awscli.sh\n60-nodejs.sh\n99-my-tool.sh'
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: a user hook the presets do not explain refuses the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'not exactly its recorded presets')"

GUEST_LS=$'50-awscli.sh\n60-nodejs.sh'
STATE_PRESETS=""
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: hooks without a preset record refuse the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'no preset record')"

STATE_PRESETS="ghost"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: a recorded preset that no longer ships refuses the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'no longer ships')"

GUEST_LS="50-awscli.sh"
STATE_PRESETS="browsers"
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries"
: >"$calls"
rc=0; out="$(fleet_watch_tick 2>&1)" || rc=$?
record "grow: hooks that are not the recorded preset's refuse the create" "0/yes" \
  "$(called '^scale:install')/$(has "$out" 'not exactly its recorded presets')"

unset GUEST_LS GUEST_PKGS_LIST GUEST_CKSUMS STATE_PRESETS GH_ROWS
rm -f "$RECORDS/scale-dark" "$RECORDS/scale" "$RECORDS/scale-primaries" \
  "$HOMEFIELD_STATE_DIR/routing" "$HOME/.lima/homefield-1/lima.yaml"

summary
