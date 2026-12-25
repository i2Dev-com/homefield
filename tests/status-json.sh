#!/usr/bin/env bash
# tests/status-json.sh — `homefield status --json`, the machine-readable form
# of the status report, and the human form it must not disturb.
#
# The real bin/homefield runs, through main, with a PATH that holds only stubs
# (limactl, gh, pgrep, ...): nothing reaches a VM, GitHub or the real machine.
# The limactl stub is the guest: the probes status makes (test -f, the job
# probe, the npm probe, the package list) are the code's own scripts, executed
# here against a temp directory standing in for the guest's file system. gh
# answers the rows its --jq filter would produce. The JSON form is parsed with
# the host's python3, so a syntactically invalid report cannot pass.
#
# Run:  bash tests/status-json.sh
# Exit: 0 when every case passes, 1 otherwise.

set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

BASH_BIN="$(command -v bash)"
stubs="$work/stubs"
calls="$work/calls"
root="$work/guest"
home="$work/home"
mkdir -p "$stubs" "$home"
: >"$calls"

for t in awk cat dirname grep mktemp rm sh sleep tr; do ln -s "$(command -v "$t")" "$stubs/$t"; done

# The clock is fixed: no suite reads the host's (#357).
CLOCK_EPOCH=1700000000
cat >"$stubs/date" <<EOF
#!/bin/sh
[ "\$*" = "+%s" ] || { echo "date stub: unsupported format: \$*" >&2; exit 1; }
echo $CLOCK_EPOCH
EOF
chmod +x "$stubs/date"

# A Lima listing the instance when LIMA_STATUS is set, and a second VM when
# LIMA_SECOND is set. `shell` is the guest: see the header.
fake_stub "$stubs" limactl CALLS <<'EOF'
case "$1" in
  --version) echo "limactl version 2.3.0" ;;
  list)
    if [ -n "${LIMA_LIST_FAIL:-}" ]; then echo "limactl: list failed" >&2; exit 1; fi
    [ -z "${LIMA_STATUS:-}" ] || echo "homefield ${LIMA_STATUS}"
    [ -z "${LIMA_SECOND:-}" ] || echo "${LIMA_SECOND} Running"
    ;;
  start | stop | create | delete | edit) echo "limactl stub: $1 must never be called by status" >&2; exit 98 ;;
  shell)
    shift 4
    [ "$1" != sudo ] || shift
    case "$1" in
      sh)
        script="$3"
        case "$script" in
          *'test -f'*)
            if [ -n "${LIMA_SHELL_FAIL:-}" ]; then echo "limactl: could not connect" >&2; exit 1; fi
            exec sh -c "$script" sh "$FAKE_ROOT$5"
            ;;
          *'pgrep -f'*) exec sh -c "$script" sh ;;
          *extra-packages*)
            if [ -n "${LIMA_PKGS_FAIL:-}" ]; then echo "limactl: could not connect" >&2; exit 1; fi
            printf '%s' "${GUEST_PKGS-}" ;;
          *node20*) echo "${NPM_OUT:-ok}" ;;
          *) echo "limactl stub: unexpected sh -c: $script" >&2; exit 99 ;;
        esac
        ;;
      python3) printf '%b' "${SETTING_OUT-}" ;;
      cat) exec cat "$FAKE_ROOT$2" ;;
      systemctl) exit "${SVC_ACTIVE:-0}" ;;
      *) echo "limactl stub: unexpected guest command: $*" >&2; exit 99 ;;
    esac
    ;;
esac
EOF
# gh answers the rows the code's --jq filters would produce: the runners
# GitHub lists (GH_RUNNERS: id, status, busy). GH_SLEEP=1 black-holes the call.
fake_stub "$stubs" gh CALLS <<'EOF'
case "$*" in
  "auth status"*) echo "${GH_JQ_OUT-stub-user|admin:org, repo}" ;;
  *"/actions/runners?"*)
    if [ -n "${GH_SLEEP:-}" ]; then sleep 3; fi
    [ -z "${GH_RUNNERS_FAIL:-}" ] || exit 1
    printf '%b' "${GH_RUNNERS-}"
    ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
EOF
# The job probe: pgrep's exit code decides running (0) or idle (1); any other
# failure leaves the probe's case with no answer, which is "unknown".
cat >"$stubs/pgrep" <<'EOF'
#!/bin/sh
exit "${JOB_EXIT:-1}"
EOF
chmod +x "$stubs/limactl" "$stubs/gh" "$stubs/pgrep"


# guest_fs [registered|unregistered]: the guest's file system under $root. A
# registered runner has .runner, a service name and a version.
guest_fs() {
  rm -rf "$root"
  mkdir -p "$root/opt/actions-runner"
  if [ "${1:-registered}" = registered ]; then
    echo '{}' >"$root/opt/actions-runner/.runner"
    printf '%s' 'actions.runner.acme.test.service' >"$root/opt/actions-runner/.service"
    printf '%s' '2.338.0' >"$root/opt/actions-runner/.provisioned-version"
  fi
}

settings='my-mac-homefield\nhttps://github.com/acme\n42\n'
# One run of status with the stubs as PATH: out (stdout), err (stderr), rc.
# stat [VAR=value ...] -- [status arguments]
stat() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$calls"
  out="$(env -i HOME="$home" PATH="$stubs" CALLS="$calls" FAKE_ROOT="$root" HOMEFIELD_GH_TIMEOUT=2 \
    LIMA_STATUS=Running SETTING_OUT="$settings" GH_RUNNERS='42\tonline\tfalse\n' \
    "${envs[@]+"${envs[@]}"}" \
    "$BASH_BIN" "$ROOT/bin/homefield" status "$@" 2>"$work/err" </dev/null)"
  rc=$?
  err="$(cat "$work/err")"
}

# json_field <json> <python expression on d>: evaluate a field of the parsed
# object, so a malformed report fails loudly instead of matching by luck.
json_field() {
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); e=sys.argv[2]; print(eval(e, {"d": d}))' "$1" "$2" 2>/dev/null
}

healthy=(GH_RUNNERS='42\tonline\tfalse\n' GUEST_PKGS='libpq-dev ' JOB_EXIT=1)

# ── the healthy single VM ────────────────────────────────────────────────────
guest_fs registered
stat "${healthy[@]}" -- --instance homefield --json
record "healthy: exits 0" "0" "$rc"
record "healthy: stdout is JSON only" "yes/no" "$(has "$out" '"instance": "homefield"')/$(has "$out" 'VM homefield:')"
record "healthy: parses, healthy true" "True/True" "$(json_field "$out" 'd["healthy"]')/$(json_field "$out" 'd["vm"]["status"] == "Running"')"
record "healthy: registered, with the runner's details" "True/my-mac-homefield/42" \
  "$(json_field "$out" 'd["registered"]')/$(json_field "$out" 'd["runner"]["name"]')/$(json_field "$out" 'd["runner"]["id"]')"
record "healthy: on_github listed online, service running, job idle" "listed/online/running/idle" \
  "$(json_field "$out" 'd["on_github"]["state"]')/$(json_field "$out" 'd["on_github"]["status"]')/$(json_field "$out" 'd["service"]["state"]')/$(json_field "$out" 'd["job"]["state"]')"
record "healthy: version, npm, extra packages as an array" "2.338.0/ok/['libpq-dev']" \
  "$(json_field "$out" 'd["version"]')/$(json_field "$out" 'd["npm"]')/$(json_field "$out" 'd["extra_packages"]')"

# ── the human form is unchanged ──────────────────────────────────────────────
stat "${healthy[@]}" -- --instance homefield
record "human: exits 0" "0" "$rc"
want='VM homefield: Running
runner: my-mac-homefield, registered at https://github.com/acme
github: listed
service: running
job: idle
runner version: 2.338.0
npm: ok
extra packages: libpq-dev 
labels: see https://github.com/organizations/acme/settings/actions/runners (not stored in the VM)'
record "human: the report, line for line" "yes" "$( [ "$out" = "$want" ] && echo yes || echo no )"

# ── the unhealthy answers ────────────────────────────────────────────────────
stat "${healthy[@]}" JOB_EXIT=0 -- --instance homefield --json
record "job running: state running, still healthy, exit 0" "running/True/0" \
  "$(json_field "$out" 'd["job"]["state"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" NPM_OUT=broken -- --instance homefield --json
record "npm broken: broken, unhealthy, exit 1" "broken/False/1" \
  "$(json_field "$out" 'd["npm"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" NPM_OUT=garbage -- --instance homefield --json
record "npm unknown: unknown, unhealthy, exit 1" "unknown/False/1" \
  "$(json_field "$out" 'd["npm"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" GH_RUNNERS='43\tonline\tfalse\n' -- --instance homefield --json
record "runner not listed: not_listed, unhealthy, exit 1" "not_listed/False/1" \
  "$(json_field "$out" 'd["on_github"]["state"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" GH_SLEEP=1 -- --instance homefield --json
record "gh times out: timeout, healthy (unproven is not unhealthy), exit 0" "timeout/True/0" \
  "$(json_field "$out" 'd["on_github"]["state"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" SVC_ACTIVE=3 -- --instance homefield --json
record "service down: not_running with its unit; the ask answered, so exit 0" "not_running/actions.runner.acme.test.service/True/0" \
  "$(json_field "$out" 'd["service"]["state"]')/$(json_field "$out" 'd["service"]["unit"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" LIMA_SHELL_FAIL=1 -- --instance homefield --json
record "the VM cannot be asked: unhealthy, exit 1, no runner" "1/False/None" \
  "$rc/$(json_field "$out" 'd["healthy"]')/$(json_field "$out" 'd["registered"]')"

stat "${healthy[@]}" LIMA_PKGS_FAIL=1 -- --instance homefield --json
record "the packages probe fails: the report still renders, empty list" "[]/True/0" \
  "$(json_field "$out" 'd["extra_packages"]')/$(json_field "$out" 'd["healthy"]')/$rc"

guest_fs unregistered
stat "${healthy[@]}" -- --instance homefield --json
record "unregistered: registered false, healthy, exit 0" "False/True/0" \
  "$(json_field "$out" 'd["registered"]')/$(json_field "$out" 'd["healthy"]')/$rc"

# ── a VM the demand scaler stopped (#368) ────────────────────────────────────
# The guest cannot be asked, so the runner comes from the scaler's records.
rec="$home/.local/state/homefield/route-watcher"
mkdir -p "$rec"
echo 'homefield|https://github.com/acme|homefield-ci|42' >"$rec/scale-dark"
days_down() { echo "homefield|https://github.com/acme|homefield-ci||$(( CLOCK_EPOCH - $1 * 86400 ))||42" >"$rec/scale-primaries"; }
days_down 3
stat "${healthy[@]}" LIMA_STATUS=Stopped GH_RUNNERS='42\toffline\tfalse\n' -- --instance homefield
record "scaled to zero: the report says who stopped it, and that GitHub lists it" "0/yes" \
  "$rc/$( [ "$out" = 'VM homefield: Stopped
scaler: stopped it when idle; its runner was last known online 3 days ago
github: listed (offline)' ] && echo yes || echo no )"
record "...the guest was not asked, which would start it" "0" "$(called '^limactl shell')"
days_down 9
stat "${healthy[@]}" LIMA_STATUS=Stopped GH_RUNNERS='42\toffline\tfalse\n' -- --instance homefield
record "...overdue for its wake: names the limit and the command" "0/yes" \
  "$rc/$(has "$out" 'after 14 days without connecting: bin/homefield start --instance homefield')"
days_down 16
stat "${healthy[@]}" LIMA_STATUS=Stopped GH_RUNNERS='43\tonline\tfalse\n' -- --instance homefield
record "...GitHub removed its runner: says so with the recovery, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" 'github: NOT listed')/$(has "$out" 'install --instance homefield --url https://github.com/acme, with the --name, --label and --group')"
stat "${healthy[@]}" LIMA_STATUS=Stopped GH_RUNNERS='43\tonline\tfalse\n' -- --instance homefield --json
record "...the same in JSON: not_listed, unhealthy, exit 1" "1/False/not_listed/None" \
  "$rc/$(json_field "$out" 'd["healthy"]')/$(json_field "$out" 'd["on_github"]["state"]')/$(json_field "$out" 'd["registered"]')"
stat "${healthy[@]}" LIMA_STATUS=Stopped GH_RUNNERS_FAIL=1 -- --instance homefield --json
record "...GitHub not answering is not unhealthy" "0/True/not_checked" \
  "$rc/$(json_field "$out" 'd["healthy"]')/$(json_field "$out" 'd["on_github"]["state"]')"
rm -rf "${home:?}/.local"
stat "${healthy[@]}" LIMA_STATUS=Stopped -- --instance homefield
record "a VM stopped by hand: the one line, GitHub not asked" "0/VM homefield: Stopped/0" "$rc/$out/$(called '^gh api')"

stat "${healthy[@]}" LIMA_STATUS= -- --instance homefield --json
record "not created: created false, healthy, exit 0" "False/True/0" \
  "$(json_field "$out" 'd["vm"]["created"]')/$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" LIMA_LIST_FAIL=1 -- --instance homefield --json
record "lima cannot be asked: status null, unhealthy, exit 1" "None/False/1" \
  "$(json_field "$out" 'd["vm"]["status"]')/$(json_field "$out" 'd["healthy"]')/$rc"

# ── option handling ──────────────────────────────────────────────────────────
stat "${healthy[@]}" -- --instance homefield --json --bogus
record "unknown option: refused, naming it" "nonzero/yes" "$(nonzero "$rc")/$(has "$err" 'status: unknown option --bogus')"

# ── every VM on the Mac ──────────────────────────────────────────────────────
guest_fs registered
mkdir -p "$home/.lima/homefield" "$home/.lima/second"
printf '%s\n' '# Lima VM for the local GitHub Actions runner.' >"$home/.lima/homefield/lima.yaml"
printf '%s\n' '# Lima VM for the local GitHub Actions runner.' >"$home/.lima/second/lima.yaml"

stat "${healthy[@]}" LIMA_SECOND=second -- --json
record "two VMs: the wrapper, both listed" "yes/yes/2" \
  "$(has "$out" '"instances": ["homefield", "second"]')/$(has "$out" '"healthy"')/$(json_field "$out" 'len(d["vms"])')"
record "two VMs: healthy, exit 0" "True/0" "$(json_field "$out" 'd["healthy"]')/$rc"

stat "${healthy[@]}" LIMA_SECOND=second NPM_OUT=broken -- --json
record "two VMs, one broken: wrapper unhealthy, exit 1" "False/1" "$(json_field "$out" 'd["healthy"]')/$rc"

# A child that dies before it renders (a refused command, a killed process)
# must not leave an empty entry that makes the whole document invalid JSON:
# the wrapper reports the failure as an object instead.
# shellcheck disable=SC2016  # inner bash -c expands its own vars
out="$(HOMEFIELD_SOURCE_ONLY=1 "$BASH_BIN" -c '
  . "$1"
  instance_command() { return 1; }
  status_many "$(printf "homefield\nsecond")" 1
' _ "$ROOT/bin/homefield" 2>/dev/null)"
rc=$?
record "status_many --json, a child dead before rendering: exit 1, still one valid document" "1/2/homefield/second" \
  "$rc/$(json_field "$out" 'len(d["vms"])')/$(json_field "$out" 'd["vms"][0]["instance"]')/$(json_field "$out" 'd["vms"][1]["instance"]')"
record "...the wrapper is unhealthy and each failure object names the exit" "False/True/True" \
  "$(json_field "$out" 'd["healthy"]')/$(json_field "$out" 'd["vms"][0]["error"].endswith("(exit 1)")')/$(json_field "$out" 'd["vms"][1]["error"].endswith("(exit 1)")')"

stat "${healthy[@]}" LIMA_SECOND=second --
record "two VMs, human: two blocks, no JSON" "yes/no/0" \
  "$(has "$out" 'VM second: Running')/$(has "$out" '"vms"')/$rc"

# One VM under a non-default name, no --instance: the report is about THAT VM
# (vm_dispatch assigned the discovered name; the default name's "not created"
# must not stand in for it).
mkdir -p "$home/.lima/codesamplez"
printf '%s\n' '# Lima VM for the local GitHub Actions runner.' >"$home/.lima/codesamplez/lima.yaml"
rm -rf "$home/.lima/second"
stat "${healthy[@]}" LIMA_SECOND=codesamplez LIMA_STATUS= --
record "one VM, non-default name: the discovered VM is reported" "yes/no/0" \
  "$(has "$out" 'VM codesamplez: Running')/$(has "$out" 'VM homefield: not created')/$rc"
stat "${healthy[@]}" LIMA_SECOND=codesamplez LIMA_STATUS= -- --json
record "one VM, non-default name: the JSON names it" "codesamplez/True/0" \
  "$(json_field "$out" 'd["instance"]')/$(json_field "$out" 'd["healthy"]')/$rc"

rm -rf "$home/.local/state/homefield"
stat "${healthy[@]}" -- --json
record "loopback: unknown when state file absent" "unknown" \
  "$(json_field "$out" 'd["loopback"]["state"]')"

mkdir -p "$home/.lima/homefield" "$home/.local/state/homefield"
printf 'networkOpts:\n  hostLoopback: false\n' >"$home/.lima/homefield/lima.yaml"
printf 'loopback_state=verified\nloopback_lima_version=2.3.0\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "loopback: verified in json when recorded" "verified" \
  "$(json_field "$out" 'd["loopback"]["state"]')"

printf 'loopback_state=not-verified\nloopback_lima_version=2.3.0\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "loopback: not-verified in json when recorded" "not-verified" \
  "$(json_field "$out" 'd["loopback"]["state"]')"

printf 'loopback_state=verified\nloopback_lima_version=2.2.0\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "loopback: stale in json when Lima upgraded" "stale" \
  "$(json_field "$out" 'd["loopback"]["state"]')"
rm -rf "$home/.local/state/homefield"

# The sleep/wake watcher's facts, for a VM with the automatic fallback on:
# the agent's presence and the last run, and nothing when the fallback is off.
mkdir -p "$home/.local/state/homefield" "$home/Library/LaunchAgents"
printf 'auto_route=1\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "route_watcher: no agent is installed=false, no run yet" "False/None" \
  "$(json_field "$out" 'd["route_watcher"]["installed"]')/$(json_field "$out" 'd["route_watcher"]["last_run"]')"

mkdir -p "$home/.local/state/homefield/route-watcher"
printf 'last_run=1\nlast_run_at=2026-11-20 08:00:00\nlast_mode=wake\nlast_result=ok\n' >"$home/.local/state/homefield/route-watcher/state"
: >"$home/Library/LaunchAgents/com.homefield.route-watcher.plist"
stat "${healthy[@]}" -- --json
record "route_watcher: the agent and the last run's mode, result and time" "True/wake/ok/2026-11-20 08:00:00" \
  "$(json_field "$out" 'd["route_watcher"]["installed"]')/$(json_field "$out" 'd["route_watcher"]["last_mode"]')/$(json_field "$out" 'd["route_watcher"]["last_result"]')/$(json_field "$out" 'd["route_watcher"]["last_run"]')"

printf 'auto_route=0\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "route_watcher: no key when the automatic fallback is off" "False" \
  "$(json_field "$out" '"route_watcher" in d')"

# The pending restores (#342): the count of autoflip entries still waiting,
# beside the watcher facts and under the same auto_route gate. The healthy
# fixture's runner is registered at https://github.com/acme.
printf 'auto_route=1\n' >"$home/.local/state/homefield/homefield.state"
printf 'homefield-ci acme/api github.com\n' >"$home/.local/state/homefield/autoflip"
stat "${healthy[@]}" -- --json
record "pending_restore: one entry waiting in scope" "1" \
  "$(json_field "$out" 'd["pending_restore"]')"

printf 'homefield-ci acme/api github.com\nhomefield-ci other/api github.com\n' >"$home/.local/state/homefield/autoflip"
stat "${healthy[@]}" -- --json
record "pending_restore: only the runner's scope counts" "1" \
  "$(json_field "$out" 'd["pending_restore"]')"

: >"$home/.local/state/homefield/autoflip"
stat "${healthy[@]}" -- --json
record "pending_restore: nothing waiting is 0, not null" "0" \
  "$(json_field "$out" 'd["pending_restore"]')"

# The runner's settings unreadable: the scope cannot be matched, so the
# count is unknown — null, and the human form says nothing either.
stat "${healthy[@]}" SETTING_OUT='' -- --json
record "pending_restore: the runner's URL unknown is null" "None" \
  "$(json_field "$out" 'd["pending_restore"]')"
stat "${healthy[@]}" SETTING_OUT='' --
record "pending_restore, the human form: the URL unknown says nothing" "no" \
  "$(has "$out" 'pending restore')"

printf 'auto_route=0\n' >"$home/.local/state/homefield/homefield.state"
printf 'homefield-ci acme/api github.com\n' >"$home/.local/state/homefield/autoflip"
stat "${healthy[@]}" -- --json
record "pending_restore: no key when the automatic fallback is off" "False" \
  "$(json_field "$out" '"pending_restore" in d')"

# The ephemeral mode and its error records, the facts the human form prints
# as lines (tests/ephemeral.sh covers those): the reset switch, both error
# records, and whether the runner is waiting for its next registration.
printf 'ephemeral=1\nreset_vm=1\nreset_error=could not stop the VM to reset it\nephemeral_error=re-registration failed\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "ephemeral: the mode's facts in json, the runner registered and running" "True/True/could not stop the VM to reset it/re-registration failed/False" \
  "$(json_field "$out" 'd["ephemeral"]["reset_vm"]')/$(json_field "$out" 'd["ephemeral"]["reset_error"] == "could not stop the VM to reset it"')/$(json_field "$out" 'd["ephemeral"]["reset_error"]')/$(json_field "$out" 'd["ephemeral"]["error"]')/$(json_field "$out" 'd["ephemeral"]["awaiting_reregistration"]')"

stat "${healthy[@]}" SVC_ACTIVE=3 -- --json
record "ephemeral: a runner that is not running is awaiting its registration" "True" \
  "$(json_field "$out" 'd["ephemeral"]["awaiting_reregistration"]')"

guest_fs unregistered
stat "${healthy[@]}" -- --json
record "ephemeral: an unregistered runner is awaiting too, healthy per its own answer" "True/True" \
  "$(json_field "$out" 'd["ephemeral"]["awaiting_reregistration"]')/$(json_field "$out" 'd["healthy"]')"

printf 'ephemeral=0\n' >"$home/.local/state/homefield/homefield.state"
stat "${healthy[@]}" -- --json
record "ephemeral: no key when the instance is not an ephemeral runner" "False" \
  "$(json_field "$out" '"ephemeral" in d')"
rm -rf "$home/.local/state/homefield" "$home/Library/LaunchAgents"

summary