#!/usr/bin/env bash
# provision.sh on a runner that is running (#61): once it has stopped the
# service to replace the runner binary, any failure before the service is
# started again must leave the runner running, as the host-side `upgrade`
# does for the VM it stops itself. A move also restores the old service if
# uninstall or registration removal fails (#81). A first registration is
# followed straight away by its service, with the steps that can fail before
# it (#83).
#
# The real script runs, cut off before its cleanup timer, in a scratch tree:
# its absolute paths are rewritten into it and every command that would touch
# the machine (systemctl, apt-get, tar, chown, sudo, ...) is a stub on PATH.
# The systemctl stub keeps the service's state in a file and logs its calls.
# A failure is injected at one stub, named by FAIL_AT.
#
# Run:  bash tests/provision-recovery.sh
# shellcheck disable=SC2016  # the stub bodies expand when they run, not when defined
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
stubs="$work/stubs"
mkdir -p "$stubs"

# stub <name> <body>: an executable on the stubs' PATH. The bodies are single
# quoted on purpose: they expand when the stub runs, not here.
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$stubs/$1"; chmod +x "$stubs/$1"; }

stub id 'case "$1" in -u) echo 0 ;; esac'
stub hostname 'echo lima-test'
stub apt-get 'echo "apt-get $*" >>"$STATE.log"'
stub useradd 'exit 0'
stub usermod 'exit 0'
stub sleep 'exit 0'
stub pgrep 'exit 1'
stub curl 'while [ $# -gt 0 ]; do [ "$1" = -o ] && : >"$2"; shift; done'
stub sha256sum 'exit 0'
# tar -xzf <tarball> -C <dir>: fails on FAIL_AT=tar.
stub tar '[ "${FAIL_AT:-}" != tar ] || { echo "tar: injected failure" >&2; exit 1; }'
# chown -R runner:runner <home> is provision.sh's own; the rest come from the
# workspace hook. FAIL_AT=chown fails the first only.
stub chown '[ "${FAIL_AT:-}" = chown ] && [ "$1" = -R ] && { echo "chown: injected failure" >&2; exit 1; }; exit 0'
# cp: FAIL_AT=backup fails the copy of the runner's .env, leaving the
# destination empty, as a full disk would.
stub cp 'if [ "${FAIL_AT:-}" = backup ] && [ $# = 2 ] && case "$1" in */.env) true ;; *) false ;; esac; then
  : >"$2"; echo "cp: injected failure" >&2; exit 1
fi
exec /bin/cp "$@"'
# visudo -cqf <file>: FAIL_AT=visudo fails every check, so it trips on the
# narrow rule first; FAIL_AT=visudo-general fails only the general rule.
stub visudo '[ "${FAIL_AT:-}" != visudo ] || { echo "visudo: injected failure" >&2; exit 1; }
[ "${FAIL_AT:-}" = visudo-general ] && grep -q "NOPASSWD: ALL" "${@: -1}" && { echo "visudo: injected failure" >&2; exit 1; }
exit 0'
# install [-o u] [-g g] [-m mode] <src> <dst>: a copy, the mode applied, and
# every mode-bearing call logged; FAIL_AT=env fails the one onto .env.
# install -d [-m mode] <dir>...: the directories, and not logged.
stub install 'if [ "$1" = -d ]; then
  shift
  while [ $# -gt 0 ]; do case "$1" in -m) shift 2 ;; *) mkdir -p "$1"; shift ;; esac; done
  exit 0
fi
mode=""
while [ $# -gt 2 ]; do case "$1" in
  -o|-g) shift 2 ;;
  -m) mode="$2"; shift 2 ;;
  *) shift ;;
esac; done
[ "${FAIL_AT:-}" = env ] && case "$2" in */.env) echo "install: injected failure" >&2; exit 1 ;; esac
printf "%s %s\n" "${mode:-none}" "$2" >>"$STATE.installs"
cp "$1" "$2"
[ -z "$mode" ] || chmod "$mode" "$2"'
# sudo [-n] [-u user] [--preserve-env=...] <command...>: the command, as this user.
# FAIL_AT=prove fails the runner's own `sudo -n true`, proving its general rule.
stub sudo 'while [ $# -gt 0 ]; do case "$1" in -u) shift 2 ;; -n|--preserve-env=*) shift ;; *) break ;; esac; done
[ "${FAIL_AT:-}" = prove ] && [ "$*" = "true" ] && { echo "sudo: injected failure" >&2; exit 1; }
exec "$@"'
stub systemctl 'echo "systemctl $*" >>"$STATE.log"
case "$1" in
  is-active) [ -e "$STATE.active" ] ;;
  stop) rm -f "$STATE.active" ;;
  disable) rm -f "$STATE.enabled"; [ "${FAIL_AT:-}" != disable ] ;;
  # FAIL_AT=docker-dns: Docker does not start with a dns setting in its file.
  enable) if [ "$2" = --now ]; then
      [ "${FAIL_AT:-}" != docker-dns ] || ! grep -qs "\"dns\"" "$UNIT_DIR/../docker/daemon.json" || exit 1
      exit 0
    fi; [ -f "$UNIT_DIR/$2" ] || exit 1; : >"$STATE.enabled" ;;
  start|restart)
    # Docker is not the runner. FAIL_AT=docker fails its first restart only,
    # docker-dead all of them; docker-kill terminates the run at the first.
    if [ "$2" = docker ]; then
      case "${FAIL_AT:-}" in docker-dead) exit 1 ;; docker|docker-kill) ;;
        docker-dns) ! grep -qs "\"dns\"" "$UNIT_DIR/../docker/daemon.json"; exit ;; *) exit 0 ;; esac
      [ ! -e "$STATE.failed-docker" ] || exit 0
      [ "$FAIL_AT" != docker-kill ] || { : >"$STATE.failed-docker"; kill -TERM "$(cat "$STATE.pid")"; exit 0; }
      : >"$STATE.failed-docker"
      exit 1
    fi
    # FAIL_AT=start fails the first restart only, as a runner that fails once
    # and then comes back would.
    if [ "${FAIL_AT:-}" = start ] && [ "$1" = restart ] && [ ! -e "$STATE.failed-restart" ]; then
      : >"$STATE.failed-restart"
      exit 1
    fi
    [ -f "$UNIT_DIR/$2" ] || exit 1
    : >"$STATE.active" ;;
  *) exit 0 ;;
esac'
# timeout <s> getent ahostsv4 <name>: DNS_DEAD names what the servers of the
# drop-in in force do not resolve (or answer DNS_SINK for); without a drop-in,
# all resolves. DNS_KILL: the run is terminated in the middle of the check.
stub timeout 'shift; exec "$@"'
stub getent 'echo "getent $*" >>"$STATE.log"
if [ -f "$UNIT_DIR/resolved.conf.d/50-homefield.conf" ] && [ "${@: -1}" = "${DNS_DEAD:-}" ]; then
  [ -z "${DNS_KILL:-}" ] || kill -TERM "$(cat "$STATE.pid")"
  [ -n "${DNS_SINK:-}" ] || exit 2
  echo "$DNS_SINK STREAM $2"; exit 0
fi
echo "140.82.112.3 STREAM $2"'
stub journalctl '[ "${FAIL_AT:-}" != listen ] && [ -e "$STATE.active" ] && echo "Listening for Jobs"; exit 0'

# The script up to the cleanup timer, with its absolute paths in the scratch
# tree. BSD mktemp keeps a template's suffix literally, so the tarball's goes.
# The other temp files get a template in the tree too: macOS's mktemp with no
# template ignores TMPDIR, so they would land in the user's temp directory,
# where the test cannot see what a run left behind.
sed -n '1,/^# ── Cleanup timer/p' "$ROOT/vm/provision.sh" |
  sed -e "s|/opt/actions-runner|$work/runner|g" \
    -e "s|/usr/local/sbin|$work/sbin|g" \
    -e "s|/etc/sudoers.d|$work/sudoers.d|g" \
    -e "s|/etc/systemd/system|$work/systemd|g" \
    -e "s|/etc/systemd/resolved.conf.d|$work/systemd/resolved.conf.d|g" \
    -e "s|/etc/homefield|$work/etc|g" \
    -e "s|/etc/docker|$work/docker|g" \
    -e "s|/etc/needrestart|$work/needrestart|g" \
    -e "s|new_tmp /tmp/actions-runner.XXXXXX.tar.gz|new_tmp $work/tarball.XXXXXX|" \
    -e "s|^\( *\)new_tmp\$|\1new_tmp $work/tmp/tmp.XXXXXX|" \
    >"$work/provision.sh"
# The cut script installs the guest helpers from its own directory; the run
# reaches the workspace-owner install, so the staged tree carries them, with
# the same absolute paths rewritten as the script's own.
mkdir -p "$work/guest"
for f in "$ROOT"/vm/guest/*; do
  sed -e "s|/opt/actions-runner|$work/runner|g" \
    -e "s|/usr/local/sbin|$work/sbin|g" \
    -e "s|/var/log/homefield|$work/varlog|g" \
    "$f" >"$work/guest/${f##*/}"
done
record "the script was cut at its cleanup timer" "yes" "$(grep -q '^# ── Cleanup timer' "$work/provision.sh" && echo yes || echo no)"
record "every temp file gets a template in the scratch tree" "6/0" "$(grep -c '^ *new_tmp /' "$work/provision.sh")/$(grep -c '^ *new_tmp$' "$work/provision.sh")"

unit="actions.runner.test.service"
# fresh <version> <active|stopped>: a registered runner at that version.
fresh() {
  rm -rf "${work:?}/runner" "${work:?}/sbin" "${work:?}/sudoers.d" "${work:?}/etc" "${work:?}/needrestart" "${work:?}/systemd" "${work:?}"/state* "${work:?}/tmp"
  mkdir -p "$work/runner/bin" "$work/sbin" "$work/sudoers.d" "$work/etc" "$work/systemd" "$work/tmp"
  printf '#!/bin/sh\nexit 0\n' >"$work/runner/bin/installdependencies.sh"
  chmod +x "$work/runner/bin/installdependencies.sh"
  cat >"$work/runner/config.sh" <<'EOF'
#!/usr/bin/env bash
echo "config $*" >>"$STATE.log"
if [ "$1" = remove ]; then
  [ "${FAIL_AT:-}" != remove ] || exit 1
  rm -f "$(dirname "$0")/.runner"
else
  [ "${FAIL_AT:-}" != register ] || exit 1
  echo '{"gitHubUrl":"https://github.com/new-scope"}' >"$(dirname "$0")/.runner"
fi
EOF
  chmod +x "$work/runner/config.sh"
  cat >"$work/runner/svc.sh" <<'EOF'
#!/usr/bin/env bash
SVC_NAME="actions.runner.test.service"
echo "svc $*" >>"$STATE.log"
case "$1" in
  uninstall)
    systemctl disable "$UNIT" || exit 1
    [ "${FAIL_AT:-}" != unit_remove ] || exit 1
    rm -f "$UNIT_DIR/$UNIT"
    [ "${FAIL_AT:-}" != marker_remove ] || exit 1
    rm -f "$(dirname "$0")/.service"
    [ "${FAIL_AT:-}" != uninstall ] || exit 1
    systemctl daemon-reload
    ;;
  install)
    [ "${FAIL_AT:-}" != svc_install ] || exit 1
    [ ! -f "$UNIT_DIR/$UNIT" ] || exit 1
    : >"$UNIT_DIR/$UNIT"
    systemctl daemon-reload
    systemctl enable "$UNIT"
    echo "$UNIT" >"$(dirname "$0")/.service"
    ;;
esac
EOF
  chmod +x "$work/runner/svc.sh"
  echo "$unit" >"$work/runner/.service"
  : >"$work/systemd/$unit"
  : >"$work/state.enabled"
  echo "$1" >"$work/runner/.provisioned-version"
  echo '{"gitHubUrl":"https://github.com/acme"}' >"$work/runner/.runner"
  echo 'LANG=C' >"$work/runner/.env"
  [ "$2" = active ] && : >"$work/state.active"
  return 0
}
# run [FAIL_AT]: provision, as root, against the scratch tree.
run() {
  PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" UNIT_DIR="$work/systemd" FAIL_AT="${1:-}" bash "$work/provision.sh" </dev/null >"$work/out" 2>&1
}
run_move() {
  printf 'RUNNER_REMOVE_TOKEN=old-token\nRUNNER_TOKEN=new-token\n' |
    PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" UNIT_DIR="$work/systemd" FAIL_AT="$1" \
      RUNNER_REREGISTER=1 RUNNER_URL=https://github.com/new-scope \
      bash "$work/provision.sh" >"$work/out" 2>&1
}
# run_first [FAIL_AT]: the first registration, on an unregistered runner.
run_first() {
  rm -f "$work/runner/.runner" "$work/runner/.service" "$work/systemd/$unit" "$work/state.enabled"
  printf 'RUNNER_TOKEN=new-token\n' |
    PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" UNIT_DIR="$work/systemd" FAIL_AT="${1:-}" \
      RUNNER_URL=https://github.com/new-scope \
      bash "$work/provision.sh" >"$work/out" 2>&1
}
running() { [ -e "$work/state.active" ] && echo running || echo stopped; }
# leftovers: the temp files a run left, in TMPDIR and where the tarball goes.
leftovers() { find "$work/tmp" "$work" -maxdepth 1 -type f \( -path "$work/tmp/*" -o -name 'tarball.*' \) | wc -l | tr -d ' '; }
enabled() { [ -e "$work/state.enabled" ] && echo enabled || echo disabled; }
unit_present() { [ -f "$work/systemd/$unit" ] && echo present || echo absent; }
# 0 when nothing ran at all, so there is no log.
calls() { [ -f "$work/state.log" ] || { echo 0; return; }; grep -c "^systemctl $1 " "$work/state.log" || true; }
svc_calls() { grep -c "^svc $1" "$work/state.log" 2>/dev/null || true; }
# perms <file>: its rwx bits, so an install's -m can be asserted.
# shellcheck disable=SC2012  # one known file, no odd names
perms() { ls -l "$1" 2>/dev/null | awk 'NR==1{print substr($1,2,9)}'; }

# nrconf <file>: the drop-in evaluated as Perl, the way needrestart reads its
# conf.d files. Prints the restart mode, then 1 if the runner's unit matches an
# override_rc entry that sets 0 (never restart), then 1 if docker's does. A file
# that is missing or does not compile prints nothing.
nrconf() {
  perl -e 'our %nrconf; do $ARGV[0]; die $@ if $@;
    my $hit = sub { my $unit = shift; scalar grep { $unit =~ $_ && $nrconf{override_rc}{$_} == 0 } keys %{$nrconf{override_rc}} };
    print "$nrconf{restart} ", $hit->("actions.runner.acme-repo.host.service") ? 1 : 0, " ", $hit->("docker.service") ? 1 : 0' "$1" 2>/dev/null
}

# The version in provision.sh, so every case replaces the binary (old) or none.
current="$(sed -n 's/^RUNNER_VERSION="\(.*\)"$/\1/p' "$ROOT/vm/provision.sh")"

echo "a running runner, replaced:"
fresh 2.0.0 active
run
rc=$?
record "success: exits 0" "0" "$rc"
record "...the runner is running" "running" "$(running)"
record "...stopped once to replace the binary, then restarted once" "1/1" "$(calls stop)/$(calls restart)"
record "...records the new version" "$current" "$(cat "$work/runner/.provisioned-version")"
record "...and leaves no temp files (#89)" "0" "$(leftovers)"
record "...the runner's general sudo rule is installed (#176)" "runner ALL=(ALL) NOPASSWD: ALL" "$(cat "$work/sudoers.d/homefield-runner")"
record "...beside the hook's narrow one, which is still there" "1" "$(grep -cF 'runner ALL=(root) NOPASSWD: ' "$work/sudoers.d/homefield-workspace-owner")"
record "...both are installed with mode 440" "yes/yes" "$(grep -qxF "440 $work/sudoers.d/homefield-runner" "$work/state.installs" && echo yes || echo no)/$(grep -qxF "440 $work/sudoers.d/homefield-workspace-owner" "$work/state.installs" && echo yes || echo no)"
record "...so others cannot read or write them" "r--r-----/r--r-----" "$(perms "$work/sudoers.d/homefield-runner")/$(perms "$work/sudoers.d/homefield-workspace-owner")"
record "...a job's apt only lists the restarts it needs, and never restarts the runner's unit or docker's (#176)" "l 1 0" "$(nrconf "$work/needrestart/conf.d/50-homefield.conf")"

for at in tar chown visudo env; do
  fresh 2.0.0 active
  run "$at"
  rc=$?
  record "$at fails: provisioning fails" "1" "$rc"
  record "...and the runner is running again" "running" "$(running)"
  record "...and leaves no temp files (#89)" "0" "$(leftovers)"
done

# The drop-in that keeps a job's apt from restarting the runner is written
# before the general rule, so a rule that fails its check leaves it in place.
fresh 2.0.0 active
run visudo-general
rc=$?
record "the general sudo rule fails its check: provisioning fails" "1" "$rc"
record "...with no general rule installed, and the needrestart drop-in already there" "absent/l 1 0" "$([ -e "$work/sudoers.d/homefield-runner" ] && echo present || echo absent)/$(nrconf "$work/needrestart/conf.d/50-homefield.conf")"
record "...the runner is running again" "running" "$(running)"
record "...and leaves no temp files (#89)" "0" "$(leftovers)"

fresh 2.0.0 active
run prove
rc=$?
record "the runner's general sudo proof fails with the runner stopped: provisioning fails" "1" "$rc"
record "...and the trap restarts it" "running/1" "$(running)/$(calls restart)"

fresh 2.0.0 active
run start
rc=$?
record "the final restart fails: provisioning fails" "1" "$rc"
record "...and the runner is restarted again, by the trap" "running/2" "$(running)/$(calls restart)"

fresh 2.0.0 active
run listen
rc=$?
record "it never logs \"Listening for Jobs\": provisioning fails" "1" "$rc"
# A restart, not a start: the runner is still active, and a start would leave
# it as it is, with the new .env.
record "...and the trap restarts the service once more" "running/2" "$(running)/$(calls restart)"
# The binary replacement stopped the runner, so the .env this run changed is
# put back too, as when only the .env changed (#89).
record "...with the .env it had" "LANG=C" "$(cat "$work/runner/.env")"
record "...and leaves no temp files" "0" "$(leftovers)"

# The .env backup fails after the binary replacement armed the recovery: it
# must not install the empty backup over the .env, which is still good.
fresh 2.0.0 active
run backup
rc=$?
record "the .env backup fails: provisioning fails" "1" "$rc"
record "...the .env is left as it was, and the runner is running again" "LANG=C/running" "$(cat "$work/runner/.env")/$(running)"

echo "a running runner, already current:"
fresh "$current" active
run chown
rc=$?
record "already current: no replacement, so no chown of _work at all" "0/0/running" "$rc/$(grep -c '^chown -R ' "$work/state.log" || true)/$(running)"

echo "a running runner, binary replaced this run:"
fresh 2.0.0 active
run chown
rc=$?
record "chown fails: provisioning fails" "1" "$rc"
# The version marker is only written after the chown: an interrupted run must
# leave the marker at the old version, so the next run re-extracts and
# repairs instead of finding the current version and skipping the chown
# forever.
record "...and the marker is not the current version, so the next run repairs" "2.0.0" \
  "$(cat "$work/runner/.provisioned-version" 2>/dev/null)"

echo "a stopped runner (the host stopped it for \`upgrade\`):"
fresh 2.0.0 stopped
run chown
rc=$?
record "chown fails: provisioning fails" "1" "$rc"
record "...and does not start what it did not stop" "stopped" "$(running)"
fresh 2.0.0 stopped
run
record "success: the runner is started" "0/running" "$?/$(running)"

echo "the saved package list (#89):"
fresh "$current" active
printf 'tree\njq\n' >"$work/etc/extra-packages"
run
rc=$?
record "a saved list of package names: installed" "0/1" "$rc/$(grep -c '^apt-get install .* docker-buildx tree jq$' "$work/state.log")"
fresh "$current" active
printf 'tree\n-oAPT::Get::AllowUnauthenticated=true\n' >"$work/etc/extra-packages"
run
rc=$?
record "an option in the saved list: refused before apt-get, saying where" "1/0/yes" \
  "$rc/$(grep -c '^apt-get' "$work/state.log" 2>/dev/null || echo 0)/$(grep -q 'extra-packages: not a package name: -oAPT' "$work/out" && echo yes || echo no)"

fresh "$current" active
printf '\ntree \n  jq git\n\n' >"$work/etc/extra-packages"
run
rc=$?
record "blank lines and spaces in the saved list (a hand edit): the names are installed" "0/1" "$rc/$(grep -c '^apt-get install .* docker-buildx tree jq git$' "$work/state.log")"
fresh "$current" active
printf -- '-oAPT::Get::AllowUnauthenticated=true\n' >"$work/etc/extra-packages"
run_move ""
rc=$?
record "a bad saved list on a move: refused before the runner is stopped" "1/0/running" "$rc/$(calls stop)/$(running)"

echo "a token into a VM that has run jobs:"
# _work is created by the first job and kept by every cleanup hook: its
# presence is the marker. A token reaches config.sh through the provisioning
# process's environment, which a root process a job left behind can read —
# so both a move and a first registration are refused before anything is
# touched.
fresh "$current" active
mkdir -p "$work/runner/_work"
run_move ""
rc=$?
record "a move into a VM that has run jobs: refused before the runner is stopped" "1/0/running" \
  "$rc/$(calls stop)/$(running)"
record "...saying why, and the fresh-VM way" "yes/yes" \
  "$(grep -q 'has run jobs' "$work/out" && echo yes || echo no)/$(grep -q 'bin/homefield reset' "$work/out" && echo yes || echo no)"
run_first ""
rc=$?
record "a first registration into a VM that has run jobs: refused before anything is provisioned" "1/0" \
  "$rc/$(grep -c '^apt-get' "$work/state.log" 2>/dev/null || echo 0)"
rm -rf "$work/runner/_work"

echo "the per-job cleanup switch (#285):"
# run_switch <value>: one provision run with RUNNER_JOB_CLEANUP set, on a
# registered runner. The switch is saved in the guest only after the .env
# carries it, the same rule the package list follows.
run_switch() {
  RUNNER_JOB_CLEANUP="$1" PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" \
    UNIT_DIR="$work/systemd" bash "$work/provision.sh" </dev/null >"$work/out" 2>&1
}
completed_line="ACTIONS_RUNNER_HOOK_JOB_COMPLETED=$work/sbin/homefield-job-cleanup.sh"
fresh "$current" active
run_switch 1
rc=$?
record "RUNNER_JOB_CLEANUP=1: the .env gains the hook line and the switch is saved" "0/yes/1" \
  "$rc/$(grep -qx "$completed_line" "$work/runner/.env" && echo yes || echo no)/$(cat "$work/etc/job-cleanup" 2>/dev/null || echo missing)"
run
rc=$?
record "a later run without the switch: the line stays (the saved value rules)" "0/yes/1" \
  "$rc/$(grep -qx "$completed_line" "$work/runner/.env" && echo yes || echo no)/$(cat "$work/etc/job-cleanup" 2>/dev/null || echo missing)"
run_switch 0
rc=$?
record "RUNNER_JOB_CLEANUP=0: the line is taken back out and the switch saved off" "0/no/0" \
  "$rc/$(grep -qx "$completed_line" "$work/runner/.env" && echo yes || echo no)/$(cat "$work/etc/job-cleanup" 2>/dev/null || echo missing)"
run
rc=$?
record "a later run without the switch: it stays off" "0/no/0" \
  "$rc/$(grep -qx "$completed_line" "$work/runner/.env" && echo yes || echo no)/$(cat "$work/etc/job-cleanup" 2>/dev/null || echo missing)"
fresh "$current" active
printf '1\n' >"$work/etc/job-cleanup"
run
rc=$?
record "a saved switch of 1 and no RUNNER_JOB_CLEANUP: the hook line is added" "0/yes" \
  "$rc/$(grep -qx "$completed_line" "$work/runner/.env" && echo yes || echo no)"
fresh "$current" active
printf 'maybe\n' >"$work/etc/job-cleanup"
run
rc=$?
record "a hand-edited saved switch that is neither 1 nor 0: refused, saying where" "1/yes" \
  "$rc/$(grep -q 'job-cleanup must hold 1 or 0' "$work/out" && echo yes || echo no)"
fresh "$current" active
RUNNER_JOB_CLEANUP=yes PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" \
  UNIT_DIR="$work/systemd" bash "$work/provision.sh" </dev/null >"$work/out" 2>&1
rc=$?
record "RUNNER_JOB_CLEANUP=yes: refused before anything runs" "1/yes" \
  "$rc/$(grep -q 'RUNNER_JOB_CLEANUP must be 1 or 0' "$work/out" && echo yes || echo no)"

echo "a move fails before old registration removal:"
fresh 2.0.0 active
run_move tar
rc=$?
record "binary replacement fails during a move: provisioning fails" "1" "$rc"
record "...the move recovery still starts the old runner" "running/1" "$(running)/$(calls start)"
for at in disable unit_remove marker_remove uninstall remove; do
  fresh "$current" active
  run_move "$at"
  rc=$?
  record "$at fails: provisioning fails" "1" "$rc"
  record "...old registration remains" "https://github.com/acme" "$(sed -n 's/.*"gitHubUrl":"\([^"]*\)".*/\1/p' "$work/runner/.runner")"
  record "...service marker is restored" "$unit" "$(cat "$work/runner/.service")"
  record "...unit exists and is enabled" "present/enabled" "$(unit_present)/$(enabled)"
  case "$at" in disable|unit_remove) installs=0 ;; *) installs=1 ;; esac
  record "...service install matches the unit state" "$installs" "$(svc_calls install)"
  record "...old service is running" "running/1" "$(running)/$(calls start)"
done
record "...removal was attempted only after successful uninstall" "1" "$(grep -c '^config remove$' "$work/state.log")"

fresh "$current" active
run_move visudo
rc=$?
record "the workspace hook's sudo rule fails during a move: provisioning fails" "1" "$rc"
record "...before the old registration is removed, which keeps its service and runs" "https://github.com/acme/$unit/0/running" "$(sed -n 's/.*"gitHubUrl":"\([^"]*\)".*/\1/p' "$work/runner/.runner")/$(cat "$work/runner/.service")/$(svc_calls install)/$(running)"

echo "a move after old registration removal:"
fresh "$current" active
run_move ""
rc=$?
record "success: provisioning exits 0" "0" "$rc"
record "...new registration replaces old" "https://github.com/new-scope" "$(sed -n 's/.*"gitHubUrl":"\([^"]*\)".*/\1/p' "$work/runner/.runner")"
record "...new service is running" "$unit/running" "$(cat "$work/runner/.service")/$(running)"
record "...old service was not restarted" "0" "$(calls start)"

fresh "$current" active
run_move register
rc=$?
record "registration fails after removal: provisioning fails" "1" "$rc"
record "...old registration is gone" "absent" "$([ -e "$work/runner/.runner" ] && echo present || echo absent)"
record "...old service is not reinstalled" "absent/0" "$([ -e "$work/runner/.service" ] && echo present || echo absent)/$(svc_calls install)"
record "...old service is not restarted" "stopped/0" "$(running)/$(calls start)"

echo "the first registration (#83):"
registration() { [ -e "$work/runner/.runner" ] && echo registered || echo unregistered; }
fresh "$current" stopped
run_first
rc=$?
record "success: exits 0" "0" "$rc"
record "...registered, with its service installed and running" "registered/$unit/present/running" "$(registration)/$(cat "$work/runner/.service")/$(unit_present)/$(running)"
fresh "$current" stopped
run_first visudo
rc=$?
record "the workspace hook's sudo rule fails: provisioning fails" "1" "$rc"
record "...before registering, so no registration is left without a service" "0/unregistered" "$(grep -c '^config ' "$work/state.log")/$(registration)"
fresh "$current" stopped
run_first prove
rc=$?
record "the runner's general sudo rule fails its proof: provisioning fails" "1" "$rc"
record "...before registering, so no registration is left without a service" "0/unregistered" "$(grep -c '^config ' "$work/state.log")/$(registration)"
fresh "$current" stopped
run_first env
rc=$?
record "writing .env fails after registering: provisioning fails" "1" "$rc"
record "...with the service already installed and enabled" "registered/$unit/present/enabled" "$(registration)/$(cat "$work/runner/.service")/$(unit_present)/$(enabled)"

echo "a service left half done (#83):"
fresh "$current" active
rm -f "$work/runner/.service" "$work/state.active"
run
rc=$?
record "a unit file with no .service (an svc.sh install cut off): provisioning succeeds" "0" "$rc"
record "...the unit is replaced, enabled and running" "$unit/present/enabled/running/1" "$(cat "$work/runner/.service")/$(unit_present)/$(enabled)/$(running)/$(svc_calls install)"
fresh "$current" active
rm -f "$work/systemd/$unit" "$work/state.active" "$work/state.enabled"
run
rc=$?
record "a .service with no unit file (an uninstall cut off): provisioning succeeds" "0" "$rc"
record "...the service is installed again, enabled and running" "$unit/present/enabled/running/1" "$(cat "$work/runner/.service")/$(unit_present)/$(enabled)/$(running)/$(svc_calls install)"

echo "provision.sh ensure-service, as uninstall runs it (#99):"
# ensure [--start]: only the subcommand, with FAIL_AT.
ensure() {
  PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" UNIT_DIR="$work/systemd" FAIL_AT="${FAIL_AT:-}" \
    bash "$work/provision.sh" ensure-service "$@" </dev/null >"$work/out" 2>&1
}
fresh "$current" stopped
rm -f "$work/state.enabled"
ensure --start
rc=$?
record "intact but disabled (an uninstall cut off): exits 0" "0" "$rc"
record "...enabled and started, not reinstalled, nothing else run" "enabled/running/0/0" "$(enabled)/$(running)/$(svc_calls install)/$(grep -c '^config ' "$work/state.log")"
fresh "$current" stopped
rm -f "$work/runner/.service"
ensure
rc=$?
record "a unit file with no .service, no --start: exits 0" "0" "$rc"
record "...reinstalled and enabled, not started" "$unit/enabled/stopped/1" "$(cat "$work/runner/.service")/$(enabled)/$(running)/$(svc_calls install)"
fresh "$current" stopped
rm -f "$work/runner/.service" "$work/systemd/$unit"
FAIL_AT=svc_install ensure --start
rc=$?
record "svc.sh install fails: exits 1, says so, starts nothing" "1/yes/0" "$rc/$(grep -q 'could not install the runner service' "$work/out" && echo yes || echo no)/$(calls start)"
for args in --strt "--start extra"; do
  fresh "$current" stopped
  rm -f "$work/runner/.service"
  # shellcheck disable=SC2086  # split on purpose: "--start extra" is two arguments
  ensure $args
  rc=$?
  record "ensure-service $args: refused with exit 2, saying so" "2/yes" "$rc/$(grep -q 'takes only --start' "$work/out" && echo yes || echo no)"
  record "...and runs nothing: no svc.sh, systemctl or config.sh call" "0/stopped" "$(if [ -f "$work/state.log" ]; then wc -l <"$work/state.log" | tr -d ' '; else echo 0; fi)/$(running)"
done

echo "the DNS servers (#345):"
dropin="$work/systemd/resolved.conf.d/50-homefield.conf"
# run_dns <servers>: one provision run with RUNNER_DNS set. dns_now: the
# servers in force, and how often this fixture's resolved was restarted.
# DNS_CMD=set-dns runs only that step.
run_dns() {
  RUNNER_DNS="$1" PATH="$stubs:$PATH" STATE="$work/state" UNIT="$unit" \
    UNIT_DIR="$work/systemd" bash -c 'echo $$ >"$STATE.pid"; exec bash "$@"' _ \
    "$work/provision.sh" ${DNS_CMD:+"$DNS_CMD"} </dev/null >"$work/out" 2>&1
}
dns_now() { printf '%s/%s' "$(sed -n 's/^DNS=//p' "$dropin" 2>/dev/null || true)" "$(grep -c '^systemctl restart systemd-resolved$' "$work/state.log" || true)"; }
# systemctl's stub restarts only units it has a file for.
fresh_dns() { fresh "$current" active; : >"$work/systemd/systemd-resolved"; echo '{"gitHubUrl":"https://ghe.example.org/acme"}' >"$work/runner/.runner"; }
fresh_dns
run
rc=$?
record "no RUNNER_DNS: no drop-in, resolved is not touched" "0//0" "$rc/$(dns_now)"
run_dns "9.9.9.9  2620:fe::fe"
rc=$?
record "RUNNER_DNS: the servers are in force, for every name" "0/9.9.9.9 2620:fe::fe/1/yes" "$rc/$(dns_now)/$(grep -qx 'Domains=~.' "$dropin" && echo yes || echo no)"
record "...proved on github.com and the registration's host, before apt" "yes" \
  "$(awk '/ahostsv4 github.com$/{a=1} /ahostsv4 ghe.example.org$/{b=1} /^apt-get/{exit} END{print (a&&b)?"yes":"no"}' <(sed -n '/restart systemd-resolved/,$p' "$work/state.log"))"
run
rc=$?
record "a later run without it: kept, no second restart" "0/9.9.9.9 2620:fe::fe/1" "$rc/$(dns_now)"
run_dns "9.9.9.9 2620:fe::fe"
rc=$?
record "the same servers again: no restart" "0/9.9.9.9 2620:fe::fe/1" "$rc/$(dns_now)"
DNS_DEAD=ghe.example.org run_dns "1.2.3.4"
rc=$?
record "servers that do not know the registration's host: refused, the old ones back" "1/9.9.9.9 2620:fe::fe/3/yes" \
  "$rc/$(dns_now)/$(grep -q 'ghe.example.org does not resolve through 1.2.3.4' "$work/out" && echo yes || echo no)"
run_dns ""
rc=$?
record "RUNNER_DNS empty: the drop-in is gone, resolved restarted" "0//4/gone" "$rc/$(dns_now)/$([ -e "$dropin" ] && echo there || echo gone)"
run_dns "9.9.9.9"
DNS_DEAD=github.com run_dns "9.9.9.9"
rc=$?
record "servers already in force that no longer answer: refused, though nothing changed" "1/9.9.9.9/5" "$rc/$(dns_now)"
DNS_DEAD=github.com DNS_SINK=0.0.0.0 run_dns "1.2.3.4"
rc=$?
record "servers that answer 0.0.0.0 for GitHub: refused, the old ones back" "1/9.9.9.9" "$rc/$(sed -n 's/^DNS=//p' "$dropin")"
DNS_DEAD=github.com DNS_KILL=1 run_dns "1.2.3.4"
rc=$?
record "a run terminated during the check: the old servers are back" "nonzero/9.9.9.9" "$(nonzero "$rc")/$(sed -n 's/^DNS=//p' "$dropin")"
fresh_dns
DNS_CMD=set-dns run_dns "9.9.9.9"
rc=$?
record "set-dns: applies the servers and does nothing else" "0/9.9.9.9/1/0" "$rc/$(dns_now)/$(grep -c '^apt-get' "$work/state.log" || true)"
fresh_dns
DNS_DEAD=github.com run_dns "1.2.3.4"
rc=$?
record "dead servers on a VM that had none: refused before apt, no drop-in left" "1/gone/0" \
  "$rc/$([ -e "$dropin" ] && echo there || echo gone)/$(grep -c '^apt-get' "$work/state.log" || true)"
record "RUNNER_DNS takes addresses only" "ok/ok/reject/reject/reject" \
  "$(provision_verdict RUNNER_DNS '1.1.1.1 2606:4700::1111')/$(provision_verdict RUNNER_DNS '')/$(provision_verdict RUNNER_DNS dns.example.com)/$(provision_verdict RUNNER_DNS 1.1.1.999)/$(provision_verdict RUNNER_DNS $'1.1.1.1\n8.8.8.8')"

echo "Docker's DNS servers (#367):"
djson="$work/docker/daemon.json"
# docker_now: daemon.json on one line, and how often Docker was restarted.
docker_now() { printf '%s %s' "$(tr -d ' \n' <"$djson" 2>/dev/null || echo none)" "$(grep -c '^systemctl restart docker$' "$work/state.log" || true)"; }
fresh_docker() { fresh_dns; rm -rf "${work:?}/docker" "$work/etc/docker-dns" "$work/etc/docker-dns.pending" "$work/state.failed-docker" "$work/systemd/resolved.conf.d"; rm -f "$dropin"; mkdir -p "$work/docker"; [ $# -eq 0 ] || printf '%s\n' "$1" >"$djson"; }
fresh_docker
run
rc=$?
record "no RUNNER_DNS: no daemon.json, Docker is not restarted" "0 none 0" "$rc $(docker_now)"
DNS_CMD=set-dns run_dns "9.9.9.9 2620:fe::fe 1.1.1.1"
record "set-dns: Docker is left for the full run" "none 0" "$(docker_now)"
run
rc=$?
record "...which has no RUNNER_DNS and still gives Docker the saved servers, IPv4 only" '0 {"dns":["9.9.9.9","1.1.1.1"]} 1' "$rc $(docker_now)"
run
rc=$?
record "a later run: kept, no second restart" '0 {"dns":["9.9.9.9","1.1.1.1"]} 1' "$rc $(docker_now)"
run_dns "8.8.8.8"
rc=$?
record "other servers: replaced" '0 {"dns":["8.8.8.8"]} 2' "$rc $(docker_now)"
sed -i.bak 's/^DNS=.*/DNS=9.9.9.9 1.1.1.1#one.one 8.8.4.4:5353/' "$dropin" && rm -f "$dropin.bak"
run
rc=$?
record "a drop-in edited by hand: a server's name goes, an entry Docker does not take is skipped" '0 {"dns":["9.9.9.9","1.1.1.1"]} 3' "$rc $(docker_now)"
run_dns "2620:fe::fe"
rc=$?
record "IPv6 servers only: Docker goes back to its own list" "0 none 4" "$rc $(docker_now)"
fresh_docker '{"registry-mirrors": ["https://m.example"], "log-level": "warn"}'
chmod 640 "$djson"
ln "$djson" "$work/old-daemon.json"
run_dns "9.9.9.9"
rc=$?
record "a daemon.json of the user's: the other keys stay" '0 {"registry-mirrors":["https://m.example"],"log-level":"warn","dns":["9.9.9.9"]} 1' "$rc $(docker_now)"
record "...replaced by rename, with its mode, and no temp file left" "yes/1/1" \
  "$([ "$djson" -ef "$work/old-daemon.json" ] && echo no || echo yes)/$(find "$djson" -perm 640 | grep -c .)/$(find "$work/docker" -type f | wc -l | tr -d ' ')"
run_dns ""
rc=$?
record "...and RUNNER_DNS empty takes out only ours" '0 {"registry-mirrors":["https://m.example"],"log-level":"warn"} 2' "$rc $(docker_now)"
fresh_docker '{"dns": ["10.0.0.1"]}'
run_dns "9.9.9.9"
rc=$?
record "a dns setting of the user's: kept, and said" '0 {"dns":["10.0.0.1"]} 0/1' "$rc $(docker_now)/$(grep -c 'has a dns setting of its own' "$work/out")"
run_dns ""
rc=$?
record "...and not taken out with ours" '0 {"dns":["10.0.0.1"]} 0' "$rc $(docker_now)"
fresh_docker '{"dns": '
run_dns "9.9.9.9"
rc=$?
record "a daemon.json that is not JSON: left alone, and said" '0 {"dns": 0/1' "$rc $(tr -d '\n' <"$djson" | sed 's/ $//') $(docker_now | sed 's/.* //')/$(grep -c 'is not a JSON object' "$work/out")"
fresh_docker '{"log-level": "warn"}'
FAIL_AT=docker run_dns "9.9.9.9"
rc=$?
record "Docker does not start with the servers: the old file and Docker are back, said, and the run goes on" '0 {"log-level":"warn"} 2/gone/1' \
  "$rc $(docker_now)/$([ -e "$work/etc/docker-dns" ] && echo there || echo gone)/$(grep -c 'did not start with the dns setting' "$work/out")"
run
rc=$?
record "...and the next run applies the servers" '0 {"log-level":"warn","dns":["9.9.9.9"]} 3' "$rc $(docker_now)"
fresh_docker '{"log-level": "warn"}'
FAIL_AT=docker-dead run_dns "9.9.9.9"
rc=$?
record "Docker does not start on the old file either: the run fails, the old file is back" 'nonzero {"log-level":"warn"} 2' "$(nonzero "$rc") $(docker_now)"
fresh_docker '{"log-level": "warn"}'
FAIL_AT=docker-kill run_dns "9.9.9.9"
rc=$?
record "a run terminated during the restart: the old file and Docker are back" 'nonzero {"log-level":"warn"} 2' "$(nonzero "$rc") $(docker_now)"

fresh_docker '{"log-level": "warn"}'
run_dns "9.9.9.9"
echo 9.9.9.9 >"$work/etc/docker-dns.pending"; rm -f "$work/etc/docker-dns"
run
rc=$?
record "a run killed before the restart: the next one restarts Docker, once" '0 {"log-level":"warn","dns":["9.9.9.9"]} 2' "$rc $(docker_now)"
run_dns ""
rc=$?
record "...and still knows the setting is ours" '0 {"log-level":"warn"} 3' "$rc $(docker_now)"
echo '{"log-level": "warn", "dns": ["9.9.9.9"]}' >"$djson"
echo 9.9.9.9 >"$work/etc/docker-dns.pending"
run docker-dns
rc=$?
record "...and when Docker does not start with it: taken out, before Docker is needed" '0 {"log-level":"warn"}/gone' \
  "$rc $(docker_now | sed 's/ .*//')/$([ -e "$work/etc/docker-dns.pending" ] && echo there || echo gone)"
fresh_docker
run_dns "127.0.0.1"
rc=$?
record "a resolver in the VM itself: containers cannot reach it, Docker keeps its own list" "0 none 0" "$rc $(docker_now)"
fresh_docker
mkdir -p "$work/systemd/resolved.conf.d"
printf '[Resolve]\nDNS=10.0.0.53 9.9.9.9' >"$work/systemd/resolved.conf.d/10-corp.conf"
run
record "a resolved drop-in of the user's alone: Docker is left alone" "none 0" "$(docker_now)"
run_dns "9.9.9.9"
rc=$?
record "...with RUNNER_DNS: containers keep its servers too" '0 {"dns":["10.0.0.53","9.9.9.9"]} 1' "$rc $(docker_now)"
fresh_docker
mkdir -p "$work/etc/provision.d"
printf '%s\n' "echo '{\"log-level\": \"warn\"}' >'$djson'" >"$work/etc/provision.d/50-mirror.sh"
run_dns "9.9.9.9"
rc=$?
record "a hook that writes daemon.json: the servers are added after it" '0 {"log-level":"warn","dns":["9.9.9.9"]} 1' "$rc $(docker_now)"
rm -f "$work/etc/provision.d/50-mirror.sh"
fresh_docker
printf '{"labels": ["caf\351"]}' >"$djson"
run
rc=$?
record "a daemon.json that is not UTF-8, no RUNNER_DNS: nothing to say, nothing done" "0 0/0" "$rc $(docker_now | awk '{ print $NF }')/$(grep -c 'JSON object' "$work/out")"
fresh_docker
run_dns "9.9.9.9"
echo '{"dns": ["10.0.0.1"]}' >"$djson"
run_dns ""
echo '{"dns": ["9.9.9.9"]}' >"$djson"
run
rc=$?
record "ours replaced by the user's, later the same servers as ours were: still the user's" '0 {"dns":["9.9.9.9"]} 1' "$rc $(docker_now)"

# The OS updates section comes after the cut, so the run above never reaches
# it: check the script itself.
echo "the apt-daily timers (#176):"
record "provision.sh disables both, so a job's apt-get update finds the lists lock free" "yes" \
  "$(grep -qx 'systemctl disable --now apt-daily.timer apt-daily-upgrade.timer' "$ROOT/vm/provision.sh" && echo yes || echo no)"

echo "the final report (#89):"
# The last lines of provision.sh, with its runner_setting, against a .runner
# in the scratch tree: the runner is set up by then, so a config that cannot
# be read must not fail the run.
{
  echo 'set -euo pipefail'
  printf 'RUNNER_VERSION=9.9.9\nRUNNER_HOME=%s\n' "$work/final"
  sed -n '/^runner_setting() {/,/^}/p' "$ROOT/vm/provision.sh"
  sed -n '/^# Reports the registration/,$p' "$ROOT/vm/provision.sh"
} >"$work/final.sh"
mkdir -p "$work/final"
report() { bash "$work/final.sh" >"$work/out" 2>&1; echo "$?/$(grep -c "$1" "$work/out")"; }
echo '{"agentName":"lima-test","gitHubUrl":"https://github.com/acme"}' >"$work/final/.runner"
record "a full config: reported" "0/1" "$(report 'runner lima-test (9.9.9) registered at https://github.com/acme')"
echo '{"gitHubUrl":"https://github.com/acme"}' >"$work/final/.runner"
record "no agentName in it: exits 0, saying so" "0/1" "$(report 'could not read its name and URL')"
rm -f "$work/final/.runner"
record "no config at all: exits 0, saying so" "0/1" "$(report 'could not read its name and URL')"

summary
