#!/usr/bin/env bash
# `homefield diagnose` (#126): the one read-only report over the VM, the runner
# group on GitHub's side and the prerequisites, with the fix for each problem
# it finds, and its --json form.
#
# The real bin/homefield runs, through main, with a PATH that holds only stubs
# (limactl, gh, uname, ...): nothing reaches a VM, GitHub or the real machine,
# and what this Mac has installed never matters. The limactl stub is the
# guest: the probes that diagnose shares with install and status (the mount
# check, `test -e`, `test -f`) are the code's own scripts, executed here
# against a temp directory standing in for the guest's file system, so what
# they print is their own verdict; only commands that need a real guest
# (the runner's settings, the npm probe, the package list) are answered from
# the environment. gh answers the rows its --jq filters would produce, and
# one case applies the filters themselves to API-shaped JSON when jq exists.
#
# Run:  bash tests/diagnose.sh
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

BASH_BIN="$(command -v bash)"
stubs="$work/stubs"
calls="$work/calls"
allcalls="$work/allcalls"
root="$work/guest"
home="$work/home"
mkdir -p "$stubs" "$home"
: >"$allcalls"

for t in awk cat dirname grep mktemp rm sh sleep tr sed; do ln -s "$(command -v "$t")" "$stubs/$t"; done

# The clock is fixed: no suite reads the host's (#357).
CLOCK_EPOCH=1700000000
cat >"$stubs/date" <<EOF
#!/bin/sh
[ "\$*" = "+%s" ] || { echo "date stub: unsupported format: \$*" >&2; exit 1; }
echo $CLOCK_EPOCH
EOF
chmod +x "$stubs/date"

# A Lima with one other VM, and this one when LIMA_STATUS is set. Every call
# is logged. `shell` is the guest: see the header.
fake_stub "$stubs" limactl CALLS <<'EOF'
case "$1" in
  --version) echo "limactl version ${LIMA_VERSION:-2.3.0}" ;;
  list)
    if [ -n "${LIMA_LIST_FAIL:-}" ]; then echo "limactl: list failed" >&2; exit 1; fi
    echo "other-vm Stopped"
    [ -z "${LIMA_STATUS:-}" ] || echo "homefield ${LIMA_STATUS}"
    [ -z "${LIMA_SECOND:-}" ] || echo "${LIMA_SECOND} Running"
    ;;
  start | stop | create | delete | edit) echo "limactl stub: $1 must never be called by diagnose" >&2; exit 98 ;;
  shell)
    shift 4
    if [ -n "${LIMA_SHELL_FAIL:-}" ]; then echo "limactl: could not connect" >&2; exit 1; fi
    [ "$1" != sudo ] || shift
    case "$1" in
      sh)
        script="$3"
        case "$script" in
          *'$(mount)'*) exec "$@" ;;
          *'test -e'*) exec sh -c "$script" sh "$FAKE_ROOT$5" ;;
          *'test -f'*)
            if [ -n "${LIMA_REG_FAIL:-}" ]; then echo "limactl: could not connect" >&2; exit 1; fi
            exec sh -c "$script" sh "$FAKE_ROOT$5"
            ;;
          *extra-packages*) printf '%s' "${GUEST_PKGS-}" ;;
          *'getent ahostsv4'*) [ -z "${DNS_FAIL:-}" ] || exit 1; exec sh -c "$script" sh "$5" ;;
          *50-homefield.conf*) printf '%s' "${GUEST_DNS-}" ;;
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
# gh answers the rows the code's --jq filters would produce: the runners GitHub
# lists (GH_RUNNERS: id, status, busy), the groups (GH_GROUPS), the runners of
# a group (GH_GRP_<id>) and a group's repositories (GH_REPOS), each failing on its own switch. GH_SLEEP=1 black-holes the call.
fake_stub "$stubs" gh CALLS <<'EOF'
case "$*" in
  "--version") echo "gh version 2.90.0" ;;
  "auth status"*) echo "${GH_JQ_OUT-stub-user|admin:org, repo}" ;;
  *"-X "*) echo "gh stub: a write must never be called by diagnose" >&2; exit 98 ;;
  *"/actions/runners?"*)
    if [ -n "${GH_SLEEP:-}" ]; then sleep 3; fi
    [ -z "${GH_RUNNERS_FAIL:-}" ] || exit 1
    printf '%b' "${GH_RUNNERS-}"
    ;;
  *"/runner-groups?"*)
    [ -z "${GH_GROUPS_FAIL:-}" ] || exit 1
    printf '%b' "${GH_GROUPS-}"
    ;;
  *"/runner-groups/"*"/runners?"*)
    # The ids of the runners in one group: GH_GRP_<group id>, or a failure.
    # (the stub-only PATH has no sed: plain parameter expansion)
    all="$*"
    rest="${all#*/runner-groups/}"
    gid="${rest%%/*}"
    [ -z "${GH_GRP_FAIL:-}" ] || exit 1
    eval "ids=\${GH_GRP_$gid-}"
    printf '%b' "$ids"
    ;;
  *"/repositories?"*)
    [ -z "${GH_REPOS_FAIL:-}" ] || exit 1
    printf '%b' "${GH_REPOS-}"
    ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
EOF
cat >"$stubs/python3" <<'EOF'
#!/bin/sh
case "$1" in
  -)
    # The webhook receiver's two socket probes (webhook_port_free, then
    # webhook_receiver_answers), told apart by their scripts on stdin:
    # WEBHOOK_ANSWERS/WEBHOOK_PORT_FREE answer for them.
    input="$(cat)"
    case "$input" in
      *healthz*) exit "${WEBHOOK_ANSWERS:-0}" ;;
      *) exit "${WEBHOOK_PORT_FREE:-0}" ;;
    esac
    ;;
  *) echo "Python 3.12.0" ;;
esac
EOF
# launchctl list, for the webhook receiver's agent check.
cat >"$stubs/launchctl" <<'EOF'
#!/bin/sh
case "$1" in
  list) printf '%b' "${LAUNCHD_LIST-}" ;;
esac
EOF
cat >"$stubs/brew" <<'EOF'
#!/bin/sh
echo "Homebrew 4.3.0"
EOF
cat >"$stubs/uname" <<'EOF'
#!/bin/sh
case "$1" in
  -s) echo "${FAKE_UNAME_S:-Darwin}" ;;
  -m) echo "${FAKE_UNAME_M:-arm64}" ;;
esac
EOF
cat >"$stubs/sw_vers" <<'EOF'
#!/bin/sh
echo "26.6.2"
EOF
# What `mount` prints in the guest (MOUNT_OUT), or fails (MOUNT_FAIL).
cat >"$stubs/mount" <<'EOF'
#!/bin/sh
[ -z "${MOUNT_FAIL:-}" ] || { echo "mount: cannot read /proc/mounts" >&2; exit 1; }
printf '%s\n' "${MOUNT_OUT:-proc on /proc type proc (rw)}"
EOF
# getent ahostsv4 <name>: DNS_<first label> is what it prints for a name.
cat >"$stubs/getent" <<'EOF'
#!/bin/sh
case "$2" in
  example.com) printf '%b' "${DNS_example-104.20.23.154 STREAM\n}" ;;
  github.com) printf '%b' "${DNS_github-140.82.112.3 STREAM\n}" ;;
esac
EOF
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$stubs/timeout"
chmod +x "$stubs/getent" "$stubs/timeout" "$stubs/limactl" "$stubs/gh" "$stubs/python3" "$stubs/brew" "$stubs/uname" "$stubs/sw_vers" "$stubs/mount" "$stubs/launchctl"


# guest [registered|unregistered] [SEES_USERS]: the guest's file system under
# $root. A registered runner has .runner, a service name and a version.
guest_fs() {
  rm -rf "$root"
  mkdir -p "$root/opt/actions-runner"
  if [ "${1:-registered}" = registered ]; then
    echo '{}' >"$root/opt/actions-runner/.runner"
    printf '%s' 'actions.runner.acme.test.service' >"$root/opt/actions-runner/.service"
    printf '%s' '2.338.0' >"$root/opt/actions-runner/.provisioned-version"
  fi
  if [ "${2:-}" = SEES_USERS ]; then mkdir -p "$root/Users"; fi
}

org_settings='my-mac-homefield\nhttps://github.com/acme\n42\n'
# One run of diagnose with the stubs as PATH: out (stdout), err (stderr), rc.
# diag [VAR=value ...] -- [diagnose arguments]
diag() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$calls"
  out="$(env -i HOME="$home" PATH="${STUBS:-$stubs}" CALLS="$calls" FAKE_ROOT="$root" HOMEFIELD_GH_TIMEOUT=5 \
    LIMA_STATUS=Running SETTING_OUT="$org_settings" "${envs[@]+"${envs[@]}"}" \
    "$BASH_BIN" "$ROOT/bin/homefield" diagnose "$@" 2>"$work/err" </dev/null)"
  rc=$?
  err="$(cat "$work/err")"
  cat "$calls" >>"$allcalls"
}

# On a terminal (have_terminal forced true) with gh logged out, diagnose reads
# the same prerequisites as setup but is read-only: it never offers or runs
# `gh auth login` (#146). The gh stub fails any call it does not expect.
guest_fs
: >"$calls"
# shellcheck disable=SC2016  # the -c script is expanded by the bash it runs in
out="$(env -i HOME="$home" PATH="$stubs" CALLS="$calls" FAKE_ROOT="$root" HOMEFIELD_GH_TIMEOUT=5 HOMEFIELD_SOURCE_ONLY=1 \
  LIMA_STATUS=Running SETTING_OUT="$org_settings" GH_JQ_OUT='|' \
  "$BASH_BIN" -c '. "$1"; have_terminal() { true; }; main diagnose' _ "$ROOT/bin/homefield" 2>&1 </dev/null)"
rc=$?
record "diagnose on a terminal with gh logged out: reports it, never offers or runs a login" "yes/no/0" \
  "$(has "$out" "gh not logged in: run 'gh auth login -h github.com'")/$(has "$out" '[Y/n]')/$(called 'auth login')"

# A healthy organization runner in the group homefield-ci, which admits two
# repositories.
org_groups='Default\tall\tfalse\t1\nhomefield-ci\tselected\tfalse\t7\n'
healthy=(GH_RUNNERS='41\tonline\ttrue\n42\tonline\tfalse\n' GH_GROUPS="$org_groups" GH_GRP_1='' GH_GRP_7='41\n42\n'
  GH_REPOS='acme/app\nacme/web\n' GUEST_PKGS='libpq-dev ')

echo "healthy:"
guest_fs
diag "${healthy[@]}" --
record "healthy: exits 0 and says so" "0/yes" "$rc/$(has "$out" 'Summary: healthy.')"
record "...the VM, created and Running" "yes/yes" "$(has "$out" 'VM homefield:')/$(has "$out" '  - Created: yes (Running)')"
record "...isolation verified from the guest" "yes" "$(has "$out" '  - Isolation: verified (no host data mounts, /Users hidden)')"
record "...registered, with the name, the id and where" "yes" "$(has "$out" '  - Registered: yes (my-mac-homefield, id 42, at https://github.com/acme)')"
record "...listed on GitHub, online and idle" "yes" "$(has "$out" '  - On GitHub: listed (online, idle)')"
record "...the service, the version, the packages and npm" "yes/yes/yes/yes" "$(has "$out" '  - Service: running (actions.runner.acme.test.service)')/$(has "$out" '  - Version: 2.338.0')/$(has "$out" '  - Extra packages: libpq-dev')/$(has "$out" '  - npm: ok')"
record "...the group: selected repositories, public off" "yes" "$(has "$out" '  - Group: homefield-ci (selected repositories, public off)')"
record "...and the repositories in it" "yes" "$(has "$out" '  - Repositories in group: acme/app, acme/web')"
record "...the prerequisites, from preflight's checks" "yes/yes/yes" "$(has "$out" 'Prerequisites:')/$(has "$out" '  - OK    Lima 2.3.0')/$(has "$out" '  - OK    gh authenticated as stub-user (admin:org scope)')"
record "...no problems and no notes" "no/no" "$(has "$out" 'problem')/$(has "$out" 'Note:')"
record "...Summary is the last line" "Summary: healthy." "$(printf '%s\n' "$out" | tail -n 1)"
record "...asked GitHub for the runner, the groups, who is in the runner's group, then its repositories" "1/1/1/1" "$(called 'orgs/acme/actions/runners?')/$(called 'orgs/acme/actions/runner-groups?')/$(called 'orgs/acme/actions/runner-groups/7/runners?')/$(called 'orgs/acme/actions/runner-groups/7/repositories')"
record "...nothing on stderr" "" "$err"

diag "${healthy[@]}" GH_RUNNERS='42\tonline\ttrue\n' --
record "a runner running a job: listed busy, still healthy" "0/yes" "$rc/$(has "$out" '  - On GitHub: listed (online, busy)')"

diag GH_RUNNERS='42\tonline\tfalse\n' GH_GRP_7='42\n' GH_GROUPS="$org_groups" GH_REPOS='' --
record "the group admits no repository yet: still healthy, with the next step" "0/yes/yes/yes" \
  "$rc/$(has "$out" '  - Repositories in group: none (run '"'"'bin/homefield adopt --repo <owner>/<repo>'"'"')')/$(has "$out" 'Summary: healthy.')/$(has "$out" '  Next: no repository is in runner group homefield-ci yet: bin/homefield adopt --repo <owner>/<repo>')"

echo "the VM:"
diag LIMA_STATUS= --
record "no VM: exits 1, says not created" "1/yes" "$rc/$(has "$out" '  - Created: no')"
record "...skips the guest checks, saying why" "yes/no" "$(has "$out" '  - Guest checks: skipped (the VM does not exist)')/$(has "$out" 'Isolation:')"
record "...with the command that creates it" "yes" "$(has "$out" '     Fix: bin/homefield install --instance homefield --url https://github.com/<org>[/<repo>]')"
record "...the group is skipped too, the prerequisites still shown" "yes/yes" "$(has "$out" '  - Group: skipped (the VM does not exist)')/$(has "$out" '  - OK    Lima 2.3.0')"
record "...the guest was never asked, GitHub neither" "0/0" "$(called 'limactl shell')/$(called 'actions/runners')"
record "...Summary names one problem" "yes" "$(has "$out" 'Summary: 1 problem found.')"

guest_fs
diag LIMA_STATUS=Stopped "${healthy[@]}" --
record "stopped VM: exits 1, says Stopped and that diagnose does not start it" "1/yes/yes" "$rc/$(has "$out" '  - Created: yes (Stopped)')/$(has "$out" '  - Guest checks: skipped (the VM is Stopped, and diagnose never starts it)')"
record "...with the command that starts it" "yes" "$(has "$out" '     Fix: bin/homefield start --instance homefield')"
record "...the VM was not started or stopped, and the guest was not even asked" "0/0/0" "$(called '^limactl start')/$(called '^limactl stop')/$(called '^limactl shell')"
record "...GitHub was not asked either" "0" "$(called '^gh api')"

# A VM the demand scaler stopped (#368): GitHub is asked about the runner in
# the scaler's record.
rec="$home/.local/state/homefield/route-watcher"
mkdir -p "$rec"
echo 'homefield|https://github.com/acme|homefield-ci|42' >"$rec/scale-dark"
echo "homefield|https://github.com/acme|homefield-ci||$(( CLOCK_EPOCH - 9 * 86400 ))||42" >"$rec/scale-primaries"
diag LIMA_STATUS=Stopped "${healthy[@]}" GH_RUNNERS='42\toffline\tfalse\n' --
record "scaled to zero, listed: one problem (it is stopped), a warning past the wake" "1/yes/yes/yes" \
  "$rc/$(has "$out" 'Summary: 1 problem found')/$(has "$out" '  - On GitHub: listed (offline, idle)')/$(has "$out" 'its runner was last known online 9 days ago')"
diag LIMA_STATUS=Stopped "${healthy[@]}" GH_RUNNERS='43\tonline\tfalse\n' --
record "scaled to zero, removed by GitHub: a problem, with the recovery" "1/yes/yes/yes" \
  "$rc/$(has "$out" 'Summary: 2 problems found')/$(has "$out" '  - On GitHub: NOT listed')/$(has "$out" 'Fix: bin/homefield reset --instance homefield (deletes the VM)')"
record "...the guest was not asked, nothing was started" "0/0" "$(called '^limactl shell')/$(called '^limactl start')"
rm -rf "${home:?}/.local"

diag LIMA_LIST_FAIL=1 --
record "Lima cannot answer: exits 1, unknown, not 'not created'" "1/yes/no" "$rc/$(has "$out" 'could not ask Lima about VM homefield')/$(has "$out" 'is not created')"
record "...Created: unknown" "yes" "$(has "$out" '  - Created: unknown')"

guest_fs unregistered
diag "${healthy[@]}" --
record "running VM with no runner registered: exits 1, isolation still checked" "1/yes/yes" "$rc/$(has "$out" '  - Registered: no')/$(has "$out" '  - Isolation: verified')"
record "...the rest skipped, saying why" "yes/yes" "$(has "$out" '  - On GitHub: skipped (no runner is registered)')/$(has "$out" '  - npm: skipped (no runner is registered)')"
record "...with the command that registers it" "yes" "$(has "$out" '     Fix: bin/homefield install --instance homefield --url')"
record "...GitHub was not asked" "0" "$(called '^gh api')"

guest_fs
diag "${healthy[@]}" LIMA_SHELL_FAIL=1 --
record "the guest cannot be reached: exits 1, isolation unknown, the rest skipped" "1/yes/yes" "$rc/$(has "$out" '  - Isolation: unknown (could not run the isolation check in VM homefield)')/$(has "$out" '  - Registered: skipped (the VM could not be asked)')"
guest_fs
diag "${healthy[@]}" LIMA_REG_FAIL=1 --
record "...or only the registration question fails: unknown, not 'not registered'" "1/yes/no" "$rc/$(has "$out" '  - Registered: unknown (could not ask the VM)')/$(has "$out" 'Registered: no')"

echo "isolation, run from the guest's own script:"
guest_fs
diag "${healthy[@]}" MOUNT_OUT='mount0 on /Users type virtiofs (rw)' --
record "a host mount: exits 1, BROKEN, with the way out" "1/yes/yes" "$rc/$(has "$out" '  - Isolation: BROKEN (VM homefield has host mounts)')/$(has "$out" 'recreate the VM without host mounts')"
record "...the checks after it still run" "yes" "$(has "$out" '  - Registered: yes (my-mac-homefield')"
guest_fs registered SEES_USERS
diag "${healthy[@]}" --
record "the guest sees /Users: exits 1, BROKEN" "1/yes" "$rc/$(has "$out" '  - Isolation: BROKEN (VM homefield can see /Users)')"
guest_fs
diag "${healthy[@]}" MOUNT_FAIL=1 --
record "mount itself fails: unknown, not 'no host mounts'" "1/yes/no" "$rc/$(has "$out" '  - Isolation: unknown (could not run the isolation check')/$(has "$out" 'Isolation: verified')"

echo "the runner on the VM:"
guest_fs
diag "${healthy[@]}" SVC_ACTIVE=3 --
record "service not running: exits 1 with the command that starts it" "1/yes/yes" "$rc/$(has "$out" '  - Service: NOT running (actions.runner.acme.test.service)')/$(has "$out" '     Fix: limactl shell homefield sudo systemctl start actions.runner.acme.test.service')"
guest_fs
rm -f "$root/opt/actions-runner/.service"
diag "${healthy[@]}" SVC_ACTIVE=3 --
record "...no service installed at all: says so, exits 1" "1/yes" "$rc/$(has "$out" '  - Service: NOT running (no service installed)')"
guest_fs
diag "${healthy[@]}" NPM_OUT=broken --
record "npm broken: exits 1, upgrade is the fix" "1/yes/yes" "$rc/$(has "$out" '  - npm: BROKEN')/$(has "$out" '     Fix: bin/homefield upgrade --instance homefield')"
diag "${healthy[@]}" NPM_OUT=garbage --
record "the npm probe gives no answer: unknown, exits 1" "1/yes" "$rc/$(has "$out" '  - npm: unknown')"
diag "${healthy[@]}" GUEST_PKGS= --
record "no extra packages: none" "yes" "$(has "$out" '  - Extra packages: none')"
diag "${healthy[@]}" --
record "DNS answers: ok, through the Mac's resolver" "0/yes" "$rc/$(has "$out" "  - DNS: ok (the Mac's resolver)")"
diag "${healthy[@]}" GUEST_DNS='1.1.1.1 8.8.8.8' --
record "...or through the servers --dns set" "0/yes" "$rc/$(has "$out" '  - DNS: ok (1.1.1.1 8.8.8.8)')"
# #345: a router answering NXDOMAIN for example.com. A note, exit 0: an
# update's own diagnose must not roll back over the network's resolver (#361).
diag "${healthy[@]}" DNS_example= --
record "a public name is filtered: a note naming --dns, still exit 0" "0/yes/yes/no" \
  "$rc/$(has "$out" '  - DNS: filtered')/$(has "$out" 'upgrade --instance homefield --dns "<ip> <ip>"')/$(has "$out" 'problem found')"
diag "${healthy[@]}" DNS_example='0.0.0.0 STREAM\n' --
record "...answered with a blocker's 0.0.0.0: filtered too" "0/yes" "$rc/$(has "$out" '  - DNS: filtered')"
diag "${healthy[@]}" DNS_example= DNS_github= --
record "no name resolves: down, a note" "0/yes/yes" "$rc/$(has "$out" '  - DNS: down')/$(has "$out" 'answers neither github.com nor example.com')"
diag "${healthy[@]}" DNS_github= --
record "only GitHub does not resolve: no-github, never ok" "0/yes/yes" "$rc/$(has "$out" '  - DNS: no-github')/$(has "$out" 'answers example.com but not github.com')"
diag "${healthy[@]}" DNS_FAIL=1 --
record "the VM does not answer the DNS check: unknown, a note" "0/yes" "$rc/$(has "$out" '  - DNS: unknown')"
rm -f "$root/opt/actions-runner/.provisioned-version"
diag "${healthy[@]}" --
record "no version file: unknown, as status says" "yes" "$(has "$out" '  - Version: unknown')"
diag "${healthy[@]}" SETTING_OUT='my-mac-homefield\n' --
record "settings that cannot be read: a problem, the rest still reported" "1/yes/yes/yes" "$rc/$(has "$out" 'its settings (/opt/actions-runner/.runner) could not be read')/$(has "$out" '  - Service: running')/$(has "$out" '  - On GitHub: skipped (the runner'"'"'s settings could not be read)')"

echo "GitHub (#76, #103):"
guest_fs
diag "${healthy[@]}" GH_RUNNERS='41\tonline\tfalse\n420\tonline\tfalse\n4\tonline\tfalse\n' --
record "registered but GitHub does not list it: exits 1, matching the id whole" "1/yes/no" "$rc/$(has "$out" '  - On GitHub: NOT listed')/$(has "$out" 'listed (online')"
record "...with the way to register it again, under its old name" "yes" "$(has "$out" 'Fix: bin/homefield reset --instance homefield (deletes the VM), then bin/homefield install --instance homefield --url https://github.com/acme --name my-mac-homefield')"
record "...the group is not looked up for a runner GitHub does not list" "yes/0" "$(has "$out" '  - Group: skipped (GitHub did not list the runner, so its group is unknown)')/$(called 'runner-groups')"
diag "${healthy[@]}" GH_RUNNERS='42\toffline\tfalse\n' --
record "listed but offline: exits 1" "1/yes/yes" "$rc/$(has "$out" '  - On GitHub: listed (offline, idle)')/$(has "$out" 'GitHub lists the runner my-mac-homefield as offline')"
diag "${healthy[@]}" GH_SLEEP=1 HOMEFIELD_GH_TIMEOUT=1 --
record "gh stalls past the timeout: not checked, not a problem" "0/yes/yes" "$rc/$(has "$out" '  - On GitHub: not checked (timed out after 1s; the network may be down)')/$(has "$out" 'Summary: healthy as far as it could be checked.')"
record "...says so as a note, and the rest is still answered from the VM" "yes/yes" "$(has "$out" '  Note: GitHub was not asked: timed out after 1s')/$(has "$out" '  - npm: ok')"
record "...and the group, which needs the same network, is not asked" "0/0" "$(called 'runner-groups')/$(called '/repositories?')"
diag "${healthy[@]}" GH_RUNNERS_FAIL=1 --
record "gh fails: not checked, needing admin access, exit unchanged" "0/yes" "$rc/$(has "$out" '  - On GitHub: not checked (needs gh with admin access to https://github.com/acme)')"
diag "${healthy[@]}" SETTING_OUT='my-mac-homefield\nhttps://github.com/acme\n\n' --
record "no runner id in the settings: not checked, saying why, gh not asked" "0/yes/0" "$rc/$(has "$out" "not checked (no runner id in the VM's settings)")/$(called 'actions/runners')"

echo "the runner group:"
diag "${healthy[@]}" GH_GROUPS='Default\tall\tfalse\t1\nhomefield-ci\tall\tfalse\t7\n' --
record "a group open to every repository: exits 1, with how to narrow it" "1/yes/yes" "$rc/$(has "$out" 'runner group homefield-ci is wider than it should be: every repository in acme can use it')/$(has "$out" 'narrow it to selected repositories with public ones off')"
record "...shown as such, with no list of repositories to ask for" "yes/yes/0" "$(has "$out" '  - Group: homefield-ci (all repositories, public off)')/$(has "$out" '  - Repositories in group: every repository in the organization')/$(called '/repositories?')"
diag "${healthy[@]}" GH_GROUPS='homefield-ci\tprivate\tfalse\t7\n' --
record "a group open to every private repository: exits 1" "1/yes" "$rc/$(has "$out" 'every private repository in acme can use it')"
diag "${healthy[@]}" GH_GROUPS='homefield-ci\tselected\ttrue\t7\n' --
record "selected repositories but public ones allowed: exits 1, public ON" "1/yes/yes" "$rc/$(has "$out" 'wider than it should be: public repositories can use it')/$(has "$out" '  - Group: homefield-ci (selected repositories, public on)')"
record "...the repositories are still listed" "yes" "$(has "$out" '  - Repositories in group: acme/app, acme/web')"
diag "${healthy[@]}" GH_RUNNERS='42\tonline\tfalse\n' GH_GRP_1='42\n' GH_GRP_7='' --
record "the Default group: a note, not a problem (the Free plan has nothing else)" "0/yes/no" "$rc/$(has "$out" '  Note: runner group Default: every repository in acme can use it; right only if you trust every repository')/$(has "$out" 'Summary: 1 problem')"
diag "${healthy[@]}" GH_RUNNERS='42\tonline\tfalse\n' GH_GRP_1='42\n' GH_GRP_7='' GH_GROUPS='Default\tall\ttrue\t1\n' --
record "...unless it allows public repositories: then it is a problem" "1/yes" "$rc/$(has "$out" 'runner group Default is wider than it should be: every repository in acme can use it, and public repositories can use it')"
diag "${healthy[@]}" GH_GROUPS_FAIL=1 --
record "gh cannot list the groups: a note with the scope to add, not a problem" "0/yes/yes" "$rc/$(has "$out" '  - Group: not checked (gh could not list the runner groups of acme')/$(has "$out" 'gh auth refresh -h github.com -s admin:org')"
diag "${healthy[@]}" GH_GRP_7='41\n' --
record "the runner is in none of the groups listed: not checked, a note" "0/yes/yes/0" "$rc/$(has "$out" "the runner (id 42) is in none of the runner groups gh listed for acme")/$(has "$out" '  Note: runner group not checked')/$(called '/repositories?')"
diag "${healthy[@]}" GH_GRP_FAIL=1 --
record "gh cannot list any group's runners: not checked, a note naming that" "0/yes/0" "$rc/$(has "$out" 'gh could not list the runners of every runner group in acme')/$(called '/repositories?')"
diag "${healthy[@]}" GH_REPOS_FAIL=1 --
record "gh cannot list the group's repositories: the group is shown, the list not checked" "0/yes/yes" "$rc/$(has "$out" '  - Group: homefield-ci (selected repositories, public off)')/$(has "$out" '  - Repositories in group: not checked (gh could not list the repositories of runner group homefield-ci)')"

echo "a repository-scoped registration:"
repo_rows=(GH_RUNNERS='42\tonline\tfalse\n' SETTING_OUT='my-mac-homefield\nhttps://github.com/acme/app\n42\n')
diag "${repo_rows[@]}" --
record "no runner groups: n/a, not an error, exits 0" "0/yes/yes" "$rc/$(has "$out" '  - Group: n/a (repository-scoped registration)')/$(has "$out" 'Summary: healthy.')"
record "...GitHub asked for the repository's runners, and for no group" "1/0" "$(called 'repos/acme/app/actions/runners?')/$(called 'runner-groups')"
record "...and the runner is reported listed" "yes" "$(has "$out" '  - On GitHub: listed (online, idle)')"

echo "prerequisites (preflight's checks):"
guest_fs
nogh="$work/stubs-nogh"
mkdir -p "$nogh"
cp -P "$stubs"/* "$nogh"/
rm -f "$nogh/gh"
STUBS="$nogh" diag "${healthy[@]}" --
record "gh missing: exits 1, FAIL with preflight's own message and fix" "1/yes/yes" "$rc/$(has "$out" "  - FAIL  gh (GitHub CLI) not found: run 'brew install gh'")/$(has "$out" "  1. gh (GitHub CLI) not found: run 'brew install gh'")"
record "...GitHub not asked, the VM still checked" "yes/yes" "$(has "$out" '  - On GitHub: not checked (needs gh with admin access')/$(has "$out" '  - Isolation: verified')"
nolima="$work/stubs-nolima"
mkdir -p "$nolima"
cp -P "$stubs"/* "$nolima"/
rm -f "$nolima/limactl"
STUBS="$nolima" diag "${healthy[@]}" --
record "Lima missing: exits 1, one problem, the VM unknown" "1/yes/yes/yes" "$rc/$(has "$out" "  - FAIL  Lima not found: run 'brew install lima'")/$(has "$out" '  - Guest checks: skipped (Lima is not installed)')/$(has "$out" 'Summary: 1 problem found.')"
diag "${healthy[@]}" GH_JQ_OUT='person|repo, read:org' --
record "a gh token without admin:org: WARN in the prerequisites, not a problem, exit 0" "0/yes/yes" "$rc/$(has "$out" '  - WARN  gh authenticated as person, no admin:org scope')/$(has "$out" 'Summary: healthy.')"
diag "${healthy[@]}" FAKE_UNAME_S=Linux --
record "not macOS: FAIL in the prerequisites, exits 1" "1/yes" "$rc/$(has "$out" '  - FAIL  needs macOS (Darwin): found Linux')"

echo "options:"
diag "${healthy[@]}" -- --bogus
record "an unknown option dies like the other commands, saying so on stderr" "1/diagnose: unknown option --bogus (see bin/homefield help)/" "$rc/${err#homefield: }/$out"
diag "${healthy[@]}" -- extra
record "a stray argument too" "1/yes" "$rc/$(has "$err" 'diagnose: unknown option extra')"
diag "${healthy[@]}" -- --json --bogus
record "...--json beside it changes nothing: still dies, prints no JSON" "1/" "$rc/$out"
diag "${healthy[@]}" HOMEFIELD_INSTANCE='bad name' --
record "an invalid instance name is refused before anything runs" "1/yes/0" "$rc/$(has "$err" 'must be a Lima instance name')/$(called 'limactl')"
out="$(env -i HOME="$home" PATH="$stubs" CALLS="$calls" "$BASH_BIN" "$ROOT/bin/homefield" help 2>&1 </dev/null)"
record "help lists diagnose and its --json" "yes/yes" "$(has "$out" '  diagnose   One read-only report')/$(has "$out" 'diagnose:
  --json')"

# ── json_str itself ─────────────────────────────────────────────────────────
echo "json_str:"
# shellcheck disable=SC2016 # the script is for the child bash to expand
js() { HOMEFIELD_SOURCE_ONLY=1 "$BASH_BIN" -c '. "$1"; json_str "$2"' _ "$ROOT/bin/homefield" "$1"; }
record "quote" '"a\"b"' "$(js 'a"b')"
record "backslash" '"a\\b"' "$(js 'a\b')"
record "backslash before a quote" '"\\\""' "$(js '\"')"
record "newline" '"a\nb"' "$(js $'a\nb')"
record "carriage return and tab" '"a\rb\tc"' "$(js $'a\rb\tc')"
record "other control characters" '"\u0001\u001f\u007f"' "$(js $'\001\037\177')"
record "UTF-8 passes through" '"é 日本"' "$(js 'é 日本')"
record "empty" '""' "$(js '')"

# The fast-path pattern must classify identically in bash and dash: POSIX
# requires a [:class:] to lead the bracket expression, and mid-class placement
# works in bash while parsing the class as literal "[" and ":" under dash (the
# guest helpers' shell) — see issue #256. The pattern itself is extracted so
# the test pins the exact characters in bin/lib/emit.sh.
patcase="$work/patcase.sh"
cat >"$patcase" <<'EOF'
case "$1" in
  *[[:cntrl:]\"\\]*) echo match ;;
  *) echo nomatch ;;
esac
EOF
pc() { "$1" "$patcase" "$2"; }
if command -v dash >/dev/null 2>&1; then
  record "the json_str fast-path pattern classifies the same under bash and dash" \
    "match/match/nomatch/match/match/nomatch" \
    "$(pc "$BASH_BIN" $'\001')/$(pc "$BASH_BIN" 'a"b')/$(pc "$BASH_BIN" plain)/$(pc dash $'\001')/$(pc dash 'a"b')/$(pc dash plain)"
else
  # dash is not installed here: pin the bash half only, and say so in the
  # label (never in the compared value — record compares for equality).
  record "the json_str fast-path pattern classifies under bash (dash not installed; dash half skipped)" \
    "match/match/nomatch" \
    "$(pc "$BASH_BIN" $'\001')/$(pc "$BASH_BIN" 'a"b')/$(pc "$BASH_BIN" plain)"
fi

# Real python3 only: on a stock Mac `python3` is a stub that opens an
# installer dialog, and the stubs above must not stand in for it here.
real_python=""
if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then real_python=1; fi
if [ -z "$real_python" ]; then
  echo "  SKIP the --json cases that parse the output: no working python3 on PATH (json_str's literal escapes above still ran)"
else
  parse() { python3 -c "$1" <<<"$out"; }
  # python3 runs on the real PATH here, not the stubs'.
  round_trip() {
    local value="$1" lit
    lit="$(js "$value")"
    printf '%s' "$value" >"$work/rt-value"
    printf '%s' "$lit" >"$work/rt-json"
    python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[2], encoding="utf-8")) == open(sys.argv[1], encoding="utf-8", newline="").read() else 1)' "$work/rt-value" "$work/rt-json"
    echo $?
  }
  record "json_str round-trips awkward values through a JSON parser" "0/0/0/0/0/0" \
    "$(round_trip 'q"uote')/$(round_trip $'back\\slash\\\\')/$(round_trip $'line\nbreak\r\n')/$(round_trip $'tab\there\001\002\037')/$(round_trip $'\177del')/$(round_trip '"} , {"healthy": true')"

  echo "--json:"
  guest_fs
  diag "${healthy[@]}" -- --json
  record "healthy: exits 0, stdout is one JSON document and nothing else" "0/0" "$rc/$(parse 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1; echo $?)"
  record "...healthy true, no problems" "True/[]" "$(parse 'import json,sys; d=json.load(sys.stdin); print(d["healthy"], d["problems"], sep="/")')"
  record "...the VM's facts" "True/Running/True/verified/True/my-mac-homefield/42/https://github.com/acme" \
    "$(parse 'import json,sys; v=json.load(sys.stdin)["vm"]; print(v["created"], v["status"], v["guest_checked"], v["isolation"]["state"], v["registered"], v["runner"]["name"], v["runner"]["id"], v["runner"]["url"], sep="/")')"
  record "...GitHub's: listed online idle, service, version, packages, npm" "listed/online/False/running/2.338.0/['libpq-dev']/ok" \
    "$(parse 'import json,sys; v=json.load(sys.stdin)["vm"]; print(v["on_github"]["state"], v["on_github"]["status"], v["on_github"]["busy"], v["service"]["state"], v["version"], v["extra_packages"], v["npm"], sep="/")')"
  record "...the group and its repositories" "organization/checked/homefield-ci/selected/False/['acme/app', 'acme/web']" \
    "$(parse 'import json,sys; g=json.load(sys.stdin)["github"]; print(g["scope"], g["group"]["state"], g["group"]["name"], g["group"]["visibility"], g["group"]["allows_public"], g["group"]["repositories"], sep="/")')"
  record "...the six prerequisites, all ok" "6/ok" "$(parse 'import json,sys; p=json.load(sys.stdin)["prerequisites"]; print(len(p), "/".join(sorted({x["status"] for x in p})), sep="/")')"

  record "...DNS: ok, no servers of its own" "ok/[]" "$(parse 'import json,sys; d=json.load(sys.stdin)["vm"]["dns"]; print(d["state"], d["servers"], sep="/")')"
  diag "${healthy[@]}" DNS_example= GUEST_DNS='1.1.1.1 8.8.8.8' -- --json
  record "filtered DNS: healthy stays true, one warning" "0/True/filtered/['1.1.1.1', '8.8.8.8']/1" \
    "$rc/$(parse 'import json,sys; d=json.load(sys.stdin); print(d["healthy"], d["vm"]["dns"]["state"], d["vm"]["dns"]["servers"], len(d["warnings"]), sep="/")')"

  diag "${healthy[@]}" GH_RUNNERS='42\tonline\tfalse\n' GH_REPOS='' -- --json
  record "an empty group: healthy, an empty list, the hint" "True/[]/1" "$(parse 'import json,sys; d=json.load(sys.stdin); print(d["healthy"], d["github"]["group"]["repositories"], len(d["hints"]), sep="/")')"

  diag LIMA_STATUS=Stopped "${healthy[@]}" -- --json
  record "stopped VM: exits 1, healthy false, the problem and its fix" "1/False/vm/bin/homefield start --instance homefield" \
    "$rc/$(parse 'import json,sys; d=json.load(sys.stdin); p=d["problems"][0]; print(d["healthy"], p["check"], p["fix"], sep="/")')"
  record "...guest not checked, the reason, nulls for what was not asked" "False/the VM is Stopped, and diagnose never starts it/None/None/skipped" \
    "$(parse 'import json,sys; v=json.load(sys.stdin)["vm"]; print(v["guest_checked"], v["skipped_reason"], v["registered"], v["extra_packages"], v["npm"], sep="/")')"
  record "...and the VM was not started (the calls say so)" "0/0" "$(called '^limactl start')/$(called '^limactl shell')"

  diag LIMA_STATUS= -- --json
  record "no VM: created false, one problem" "1/False/1" "$rc/$(parse 'import json,sys; d=json.load(sys.stdin); print(d["vm"]["created"], len(d["problems"]), sep="/")')"

  diag "${repo_rows[@]}" -- --json
  record "repository-scoped: scope repository, group n/a with null repositories" "repository/n/a/None" \
    "$(parse 'import json,sys; g=json.load(sys.stdin)["github"]; print(g["scope"], g["group"]["state"], g["group"]["repositories"], sep="/")')"

  diag "${healthy[@]}" GH_SLEEP=1 HOMEFIELD_GH_TIMEOUT=1 -- --json
  record "GitHub timed out: state timed-out, a warning, still healthy" "0/timed-out/True/1" \
    "$rc/$(parse 'import json,sys; d=json.load(sys.stdin); print(d["vm"]["on_github"]["state"], d["healthy"], len(d["warnings"]), sep="/")')"

  # Awkward values in what the report prints: a runner name with a quote, a
  # backslash and a control character, a repository and a group likewise.
  weird_name=$'ru"nn\\er\001'
  weird_group=$'gr"oup\\'
  guest_fs
  diag GH_RUNNERS='41\tonline\tfalse\n' SETTING_OUT='ru"nn\\er\001\nhttps://github.com/acme\n42\n' -- --json
  record "awkward runner name: still valid JSON, and the name round-trips" "0/$weird_name" \
    "$(parse 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1; echo $?)/$(parse 'import json,sys; print(json.load(sys.stdin)["vm"]["runner"]["name"], end="")')"
  record "...in a problem's text too (the NOT listed fix carries the name)" "True" \
    "$(parse 'import json,sys; d=json.load(sys.stdin); print(any("ru\"nn\\er\x01" in p["fix"] for p in d["problems"]))')"
  guest_fs
  diag GH_RUNNERS='42\tonline\tfalse\n' GH_GRP_7='42\n' GH_GROUPS="Default\tall\tfalse\t1\ngr\"oup\\\\\tselected\tfalse\t7\n" GH_REPOS='acme/a"pp\nacme/b\\c\n' -- --json
  record "awkward group and repository names: valid JSON, round-tripping" "0/$weird_group/['acme/a\"pp', 'acme/b\\\\c']" \
    "$(parse 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1; echo $?)/$(parse 'import json,sys; g=json.load(sys.stdin)["github"]["group"]; print(g["name"], g["repositories"], sep="/", end="")')"
fi

# ── the gh filters themselves ───────────────────────────────────────────────
# The gh stub answers with the rows the filters would produce, so a typo in a
# filter would pass everything above. With jq, apply the filters diagnose
# actually sent (read back from the call log) to API-shaped JSON.
echo "the --jq filters:"
if ! command -v jq >/dev/null 2>&1; then
  echo "  SKIP the --jq filters are not applied: no jq on PATH"
else
  guest_fs
  diag "${healthy[@]}" --
  runners_filter="$(grep -e 'actions/runners?' "$calls" | head -n 1 | sed 's/.* --jq //')"
  repos_filter="$(grep -e '/repositories?' "$calls" | head -n 1 | sed 's/.* --jq //')"
  # The shape GitHub returns for an organization's runners: no runner_group_id.
  runners_json='{"runners":[{"id":41,"name":"other","os":"Linux","status":"online","busy":true,"labels":[]},{"id":42,"name":"mine","os":"Linux","status":"offline","busy":false,"labels":[]}]}'
  record "runner filter: id, status and busy per runner" $'41\tonline\ttrue|42\toffline\tfalse' \
    "$(printf '%s' "$runners_json" | jq -r "$runners_filter" | tr '\n' '|' | sed 's/|$//')"
  group_runners_filter="$(grep -e 'runner-groups/.*/runners?' "$calls" | head -n 1 | sed 's/.* --jq //')"
  record "group runners filter: the ids" "41|42" \
    "$(printf '%s' '{"total_count":2,"runners":[{"id":41,"name":"other","status":"online","busy":true},{"id":42,"name":"mine","status":"offline","busy":false}]}' | jq -r "$group_runners_filter" | tr '\n' '|' | sed 's/|$//')"
  record "repository filter: full names" "acme/app|acme/web" \
    "$(printf '%s' '{"total_count":2,"repositories":[{"id":1,"full_name":"acme/app"},{"id":2,"full_name":"acme/web"}]}' | jq -r "$repos_filter" | tr '\n' '|' | sed 's/|$//')"
fi

echo "read-only:"
record "no call anywhere started, stopped, created, deleted or edited a VM" "0" "$(grep -c -E '^limactl (start|stop|create|delete|edit)' "$allcalls" || true)"
record "...none changed the runner service, registered or removed it" "0" "$(grep -c -E 'systemctl (start|stop|restart)|config\.sh|svc\.sh|provision\.sh' "$allcalls" || true)"
record "...and gh made no write (-X) call" "0" "$(grep -c -E '^gh .*-X ' "$allcalls" || true)"

echo "color:"
# Piped runs (this suite's diag captures stdout) must stay plain: every
# substring assertion above depends on it. --color=always colors the same
# lines; NO_COLOR beats the variable. diagnose goes through main, so the
# option reaches color_init the way a user's invocation does.
guest_fs
diag "${healthy[@]}" NPM_OUT=broken -- --color=always
esc="$(printf '\033')"
# The color wraps the word BROKEN mid-line, so the text around it stays plain:
# 'npm: ' before the escape, the reason after the reset.
record "diagnose --color=always: BROKEN word red, summary red, fix line plain" "yes/yes/yes" \
  "$(printf '%s' "$out" | grep -qF "npm: ${esc}[31mBROKEN${esc}[0m" && echo yes || echo no)/$(printf '%s' "$out" | grep -qF "${esc}[31mSummary: 1 problem found." && echo yes || echo no)/$(printf '%s' "$out" | grep -qF "${esc}     Fix:" && echo no || echo yes)"
record "...the BROKEN reason still plain after the reset" "yes" \
  "$(printf '%s' "$out" | grep -qF 'BROKEN'"${esc}"'[0m (a runner self-update' && echo yes || echo no)"
guest_fs
diag "${healthy[@]}" NPM_OUT=broken -- HOMEFIELD_COLOR=always NO_COLOR=1
record "diagnose: NO_COLOR beats HOMEFIELD_COLOR=always (piped or not)" "no" \
  "$(printf '%s' "$out" | grep -qF "${esc}" && echo yes || echo no)"
guest_fs
diag "${healthy[@]}" -- --color=never HOMEFIELD_COLOR=always
record "diagnose: --color=never beats HOMEFIELD_COLOR" "no" \
  "$(printf '%s' "$out" | grep -qF "${esc}" && echo yes || echo no)"
guest_fs
diag "${healthy[@]}" --
record "diagnose piped: no ANSI anywhere" "no" \
  "$(printf '%s' "$out" | grep -qF "${esc}" && echo yes || echo no)"

# Every VM on this Mac by default (#182): a second HomeField instance is found
# through its stored lima.yaml's header, the prerequisites are printed once,
# and each VM gets its own report as its own process.
echo "every VM on this Mac:"
mkdir -p "$home/.lima/codesamplez"
printf '%s\n' '# Lima VM for the local GitHub Actions runner.' >"$home/.lima/codesamplez/lima.yaml"
guest_fs
diag "${healthy[@]}" LIMA_SECOND=codesamplez --
record "two VMs: both reported" "yes/yes/no" "$(has "$out" 'VM homefield:')/$(has "$out" 'VM codesamplez:')/$(has "$out" 'other-vm')"
record "...the prerequisites once, before the VM blocks" "1/first" \
  "$(printf '%s\n' "$out" | grep -c 'Prerequisites:')/$(case "$(printf '%s\n' "$out" | awk '/^VM /{print NR; exit}')x" in (x) echo none ;; (*) printf '%s\n' "$out" | awk '/Prerequisites:/{p=NR} /^VM /{if (p && p < NR) print "first"; exit}' ;; esac)"
record "...each VM's own summary, so two" "2" "$(printf '%s\n' "$out" | grep -c 'Summary: healthy.')"
record "...exits 0 when both are fine" "0" "$rc"

diag "${healthy[@]}" LIMA_SECOND=codesamplez -- --json
record "--json: one object with the instances, prerequisites and vms keys" "yes/1/1" \
  "$(has "$out" '"instances": ["homefield", "codesamplez"]')/$(printf '%s\n' "$out" | grep -cF '"prerequisites": ')/$(printf '%s\n' "$out" | grep -cF '"vms": [')"
record "...one entry per VM, each a single-VM report without its own prerequisites key" "2/1" \
  "$(printf '%s\n' "$out" | grep -cE '"instance": "(codesamplez|homefield)"')/$(printf '%s\n' "$out" | grep -cF '"prerequisites"')"
record "...healthy, and it ends with the closing brace" "yes/yes" \
  "$(has "$out" '"healthy": true')/$(case "$(printf '%s\n' "$out" | tail -n 1)" in (\}) echo yes ;; (*) echo no ;; esac)"

# A prerequisite that fails is printed once and fails the command, while every
# VM's own report still runs.
guest_fs
diag "${healthy[@]}" LIMA_SECOND=codesamplez FAKE_UNAME_S=Linux --
record "a failed prerequisite: exit 1, said to affect every VM" "1/yes" \
  "$rc/$(has "$err" 'prerequisite check(s) failed above')"
record "...and both reports still printed" "yes/yes" "$(has "$out" 'VM homefield:')/$(has "$out" 'VM codesamplez:')"

rm -rf "$home/.local/state/homefield"
mkdir -p "$home/.local/state/homefield"
guest_fs
printf 'loopback_state=verified\nloopback_lima_version=2.3.0\n' >"$home/.local/state/homefield/homefield.state"
diag "${healthy[@]}" --
record "diagnose loopback=verified: human line and Summary: healthy." "0/yes/yes" \
  "$rc/$(has "$out" '  - Loopback: verified (closed)')/$(has "$out" 'Summary: healthy.')"

printf 'loopback_state=not-verified\nloopback_lima_version=2.3.0\n' >"$home/.local/state/homefield/homefield.state"
diag "${healthy[@]}" --
record "diagnose loopback=not-verified: warning and qualified summary" "0/yes/yes" \
  "$rc/$(has "$out" '  - Loopback: not verified')/$(has "$out" 'Summary: healthy as far as it could be checked.')"

printf 'loopback_state=open\nloopback_lima_version=2.3.0\n' >"$home/.local/state/homefield/homefield.state"
diag "${healthy[@]}" --
record "diagnose loopback=open: problem found and exit 1" "1/yes/yes" \
  "$rc/$(has "$out" '  - Loopback: OPEN')/$(has "$out" 'Summary: 1 problem found.')"

printf 'loopback_state=verified\nloopback_lima_version=2.2.0\n' >"$home/.local/state/homefield/homefield.state"
diag "${healthy[@]}" --
record "diagnose loopback=stale: warning and qualified summary" "0/yes/yes" \
  "$rc/$(has "$out" '  - Loopback: stale')/$(has "$out" 'Summary: healthy as far as it could be checked.')"
rm -rf "$home/.local/state/homefield"

# The sleep/wake watcher's facts, for a VM with the automatic fallback on:
# a missing agent a hint (a capability gap, not a health problem — a problem
# here made every auto-update roll back forever, #361), a failed last run a
# hint naming the log.
echo "the sleep/wake watcher:"
guest_fs
state_dir="$home/.local/state/homefield"
mkdir -p "$state_dir"
printf 'auto_route=1\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "auto_route=1, the agent missing: a hint with the fix, exit 0" "0/yes/yes/no" \
  "$rc/$(has "$out" 'Route watcher: NOT installed')/$(has "$out" 'Next: the route watcher')/$(has "$out" 'problem')"

diag "${healthy[@]}" -- --json
record "...--json says not-installed, with the hint" "yes/yes" \
  "$(has "$out" '"route_watcher": {"state": "not-installed"')/$(has "$out" 'the route watcher is not installed')"

# A real parser, because the watcher key moved around the vm object once and
# left a trailing comma behind it: a report a parser cannot read is worse
# than no report.
if command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then
  diag "${healthy[@]}" -- --json
  parsed="$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["vm"]["npm"], d["route_watcher"]["state"], sep="/")' 2>/dev/null)" && rc2=0 || rc2=1
  record "...--json parses with the watcher present (the vm object stays valid)" "0/ok/not-installed" "$rc2/$parsed"
fi

mkdir -p "$home/Library/LaunchAgents"
: >"$home/Library/LaunchAgents/com.homefield.route-watcher.plist"
diag "${healthy[@]}" --
record "the agent installed, no run recorded: no problem, exit 0" "0/yes/no" \
  "$rc/$(has "$out" 'Route watcher: installed (no run recorded yet)')/$(has "$out" 'problem')"

mkdir -p "$state_dir/route-watcher"
printf 'last_run=1\nlast_run_at=2026-11-20 08:00:00\nlast_mode=sleep\nlast_result=failed\n' >"$state_dir/route-watcher/state"
diag "${healthy[@]}" --
record "a failed last run: a hint naming the log, exit 0" "0/yes/yes" \
  "$rc/$(has "$out" 'Next: the route watcher')/$(has "$out" 'route-watcher/log')"
record "...the human line says which run failed" "yes" \
  "$(has "$out" 'last ran sleep at 2026-11-20 08:00:00: FAILED')"

diag "${healthy[@]}" -- --json
record "...--json carries the failed run" "yes" \
  "$(has "$out" '"route_watcher": {"state": "failed", "last_run": "2026-11-20 08:00:00", "last_mode": "sleep", "last_result": "failed"}')"

printf 'auto_route=0\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "auto_route=0: no watcher line, exit 0" "0/no" \
  "$rc/$(has "$out" 'Route watcher')"

# Nothing keeps the Mac awake during a job (#371). PMSET is its idle sleep in
# minutes; without it the stub is as good as absent.
cat >"$stubs/pmset" <<'EOF'
#!/bin/sh
[ -n "${PMSET:-}" ] || exit 1
printf 'Battery Power:\n displaysleep         2\n sleep                %s\nAC Power:\n sleep                0\n' "$PMSET"
EOF
chmod +x "$stubs/pmset"
watcher_plist="$home/Library/LaunchAgents/com.homefield.route-watcher.plist"
sleeps='this Mac sleeps when idle, and a job running then is lost'
diag "${healthy[@]}" PMSET=1 --
record "a Mac that sleeps when idle, the agent installed: no hint" "0/no" "$rc/$(has "$out" "$sleeps")"
printf '<key>HOMEFIELD_WATCH_KEEP_AWAKE</key>\n<string>0</string>\n' >"$watcher_plist"
diag "${healthy[@]}" PMSET=1 --
record "...the agent told not to keep it awake: a hint, exit 0" "0/yes/yes" \
  "$rc/$(has "$out" "$sleeps")/$(has "$out" 'HOMEFIELD_WATCH_KEEP_AWAKE=0 turned that off')"
rm -f "$watcher_plist"
diag "${healthy[@]}" PMSET=1 --
record "...no agent: a hint that names the fix, exit 0" "0/yes" "$rc/$(has "$out" "$sleeps: bin/homefield upgrade --auto-route")"
diag "${healthy[@]}" PMSET=0 --
record "a Mac that never sleeps when idle: no hint" "0/no" "$rc/$(has "$out" "$sleeps")"
: >"$watcher_plist"

# The pending restores (#342): entries still in autoflip are routed
# repositories on hosted runners. The VM is Running here, so a pending
# entry is a failed wake or start's restore — a problem with the fix, and
# the summary counts it.
printf 'auto_route=1\n' >"$state_dir/homefield.state"
printf 'homefield-ci acme/api github.com\n' >"$state_dir/autoflip"
diag "${healthy[@]}" --
record "a pending restore while the VM is up: a problem with the fix, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" '1 repository is still on hosted runners while VM homefield is up')/$(has "$out" 'bin/homefield start --instance homefield')"
record "...the summary names the problem" "yes" "$(has "$out" 'Summary: 1 problem found.')"

diag "${healthy[@]}" -- --json
record "...--json carries the problem and its check name" "yes/yes" \
  "$(has "$out" '"check": "pending-restore"')/$(has "$out" 'still on hosted runners')"

# An entry outside the runner's registration scope is another runner's: no
# problem.
printf 'homefield-ci other/api github.com\n' >"$state_dir/autoflip"
diag "${healthy[@]}" --
record "an out-of-scope entry: no pending-restore problem, exit 0" "0/no" \
  "$rc/$(has "$out" 'pending-restore')"

# A stopped VM's entries are the documented wait for the next start, not a
# problem: diagnose skips the guest checks and the runner's URL is unknown.
# (A stopped VM is its own diagnose problem, so the exit is still 1 — the
# assertion is that no pending-restore problem joins it.)
printf 'homefield-ci acme/api github.com\n' >"$state_dir/autoflip"
diag "${healthy[@]}" LIMA_STATUS=Stopped --
record "a pending restore while the VM is down: no pending-restore problem" "1/no" \
  "$rc/$(has "$out" 'pending-restore')"

rm -rf "$state_dir" "$home/Library/LaunchAgents"

# The instance's ephemeral mode and its error records (#333): Mac-level
# reads, so they are reported even though the guest checks above them may
# have been skipped, and an error record is a problem with re-register as
# the fix.
echo "the ephemeral mode:"
guest_fs
state_dir="$home/.local/state/homefield"
mkdir -p "$state_dir"
printf 'ephemeral=1\nreset_vm=1\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "ephemeral with the reset on: mode and reset lines, no error, exit 0" "0/yes/yes/no" \
  "$rc/$(has "$out" '  - Mode: ephemeral (one job per registration)')/$(has "$out" '  - VM reset: on (each re-register clones a fresh VM from homefield-base)')/$(has "$out" 'ERROR')"

printf 'ephemeral=1\nreset_vm=1\nreset_error=could not stop the VM to reset it\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "a failed reset: a problem with re-register as the fix, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" 'the VM reset failed (could not stop the VM to reset it)')/$(has "$out" 'bin/homefield re-register --instance homefield retries the reset')"

printf 'ephemeral=1\nephemeral_error=re-registration failed\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "a failed re-registration: a problem of its own, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" 'the ephemeral registration is in ERROR (re-registration failed)')/$(has "$out" '     Fix: bin/homefield re-register --instance homefield')"

diag "${healthy[@]}" -- --json
record "...--json carries the mode and the error, and the problem's check name" "yes/yes" \
  "$(has "$out" '"ephemeral": {"reset_vm": false, "reset_error": null, "error": "re-registration failed"}')/$(has "$out" '"check": "ephemeral"')"

printf 'ephemeral=0\n' >"$state_dir/homefield.state"
diag "${healthy[@]}" --
record "not ephemeral: no mode line, exit 0" "0/no" "$rc/$(has "$out" '  - Mode: ephemeral')"
rm -rf "$state_dir"

# The demand scaler's last tick (#333), from the record the route-watcher
# agent's helper writes. Only an installed agent has anything to say, and a
# failed tick is a hint (it self-heals on the next tick), not a problem.
echo "the demand scaler:"
guest_fs
state_dir="$home/.local/state/homefield"
mkdir -p "$state_dir/route-watcher" "$home/Library/LaunchAgents"
: >"$home/Library/LaunchAgents/com.homefield.route-watcher.plist"
diag "${healthy[@]}" --
record "the agent installed, no tick recorded: armed, no problem, exit 0" "0/yes/no" \
  "$rc/$(has "$out" '  - Demand scaler: armed (no tick recorded yet)')/$(has "$out" 'problem')"

printf 'last_tick=1\nlast_tick_at=2026-11-20 09:00:00\nlast_result=ok\nlast_action=wake\n' >"$state_dir/route-watcher/scale-state"
diag "${healthy[@]}" --
record "the last tick's result and action" "0/yes" \
  "$rc/$(has "$out" '  - Demand scaler: last tick at 2026-11-20 09:00:00: ok (wake)')"

printf 'last_tick=1\nlast_tick_at=2026-11-20 09:00:00\nlast_result=failed\nlast_action=stop\n' >"$state_dir/route-watcher/scale-state"
diag "${healthy[@]}" --
record "a failed tick: FAILED in the line, a hint naming the log, exit 0" "0/yes/yes" \
  "$rc/$(has "$out" '  - Demand scaler: last tick at 2026-11-20 09:00:00: FAILED (stop)')/$(has "$out" "the demand scaler's last tick")"

diag "${healthy[@]}" -- --json
record "...--json carries the failed tick" "yes" \
  "$(has "$out" '"demand_scaler": {"state": "failed", "last_tick": "2026-11-20 09:00:00", "last_result": "failed", "last_action": "stop"}')"

rm -rf "$home/Library/LaunchAgents"
diag "${healthy[@]}" --
record "no route-watcher agent: no scaler line" "0/no" "$rc/$(has "$out" 'Demand scaler')"
rm -rf "$state_dir"

# The webhook receiver's pieces (#333), the ones `webhook status` reports
# from the same read-only checks: the agent, the setup's config and secret,
# and the receiver's healthz. A receiver that is not serving is a problem —
# a dark VM's wake then waits for the tick interval.
echo "the webhook receiver:"
guest_fs
state_dir="$home/.local/state/homefield"
mkdir -p "$state_dir/route-watcher/webhook" "$home/Library/LaunchAgents"
: >"$home/Library/LaunchAgents/com.homefield.webhook.plist"
printf 'hostname=hooks.example.com\nport=8787\n' >"$state_dir/route-watcher/webhook/config"
printf 'secret' >"$state_dir/route-watcher/webhook/secret"
diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' "${healthy[@]}" --
record "loaded and listening: the receiver's line, no problem, exit 0" "0/yes/no" \
  "$rc/$(has "$out" '  - Webhook receiver: agent loaded, receiver listening on 127.0.0.1:8787 (https://hooks.example.com/webhook)')/$(has "$out" 'problem')"

diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' "${healthy[@]}" -- --json
record "...--json carries the receiver's pieces" "yes" \
  "$(has "$out" '"webhook": {"agent": "loaded", "config": "ok", "secret": "present", "receiver": "listening", "port": "8787", "url": "https://hooks.example.com/webhook"}')"

rm -f "$state_dir/route-watcher/webhook/secret"
diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' "${healthy[@]}" --
record "no secret: a problem, the receiver's facts still reported, exit 1" "1/yes/yes/yes" \
  "$rc/$(has "$out" "the webhook receiver's secret is missing or empty")/$(has "$out" 'secret missing')/$(has "$out" 'receiver listening on 127.0.0.1:8787')"

diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' "${healthy[@]}" -- --json
record "...--json carries the secret as missing" "yes" \
  "$(has "$out" '"webhook": {"agent": "loaded", "config": "ok", "secret": "missing", "receiver": "listening"')"

printf 'secret' >"$state_dir/route-watcher/webhook/secret"

diag "${healthy[@]}" --
record "installed but not loaded: a problem with the load command, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" '  - Webhook receiver: agent not-loaded, receiver listening')/$(has "$out" 'the webhook receiver'"'"'s agent is installed but not loaded')"

diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' WEBHOOK_ANSWERS=1 WEBHOOK_PORT_FREE=0 "${healthy[@]}" --
record "not answering: a problem naming the port and the log, exit 1" "1/yes/yes/yes" \
  "$rc/$(has "$out" 'receiver not answering')/$(has "$out" 'the webhook receiver is not answering on 127.0.0.1:8787')/$(has "$out" 'route-watcher/webhook/log')"

diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' WEBHOOK_ANSWERS=1 WEBHOOK_PORT_FREE=1 "${healthy[@]}" --
record "the port held by another process: a problem, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" 'port held by another process')/$(has "$out" '127.0.0.1:8787 is held by another process, not the webhook receiver')"

rm -f "$state_dir/route-watcher/webhook/config"
diag LAUNCHD_LIST=$'1234\t0\tcom.homefield.webhook\n' "${healthy[@]}" --
record "no config: an incomplete setup is a problem, exit 1" "1/yes/yes" \
  "$rc/$(has "$out" '  - Webhook receiver: agent loaded (setup incomplete: no config)')/$(has "$out" 'homefield webhook setup --hostname <fqdn>')"

rm -rf "$state_dir" "$home/Library/LaunchAgents"
diag "${healthy[@]}" --
record "no webhook agent: no receiver line" "0/no" "$rc/$(has "$out" 'Webhook receiver')"

# A multi-VM --json run whose child dies before it renders must not wrap an
# empty entry: the failure is an object, and the document still parses.
echo "a child that dies before it renders:"
# shellcheck disable=SC2016  # inner bash -c expands its own vars
out="$(HOMEFIELD_SOURCE_ONLY=1 "$BASH_BIN" -c '
  . "$1"
  # The parent collects the prerequisites before it calls the children, and
  # this source-only subprocess inherits the caller PATH (the suite diag
  # helper isolates PATH; this one does not): stub the collection so the
  # regression test cannot run the real host tools.
  preflight_collect() { PF_NAME=(stub) PF_LEVEL=(ok) PF_MSG=("stubbed"); }
  instance_command() { return 1; }
  diagnose_many "$(printf "homefield\nsecond")" 1
' _ "$ROOT/bin/homefield" 2>/dev/null)"
rc=$?
record "diagnose_many --json, a child dead before rendering: exit 1, still one valid document" "1/2/homefield/second" \
  "$rc/$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(len(d["vms"]), d["vms"][0]["instance"], d["vms"][1]["instance"], sep="/")' "$out" 2>/dev/null)"
record "...each failure object names the exit, and the wrapper is unhealthy" "True/False" \
  "$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["vms"][0]["error"].endswith("(exit 1)"), d["healthy"], sep="/")' "$out" 2>/dev/null)"

summary
