#!/usr/bin/env bash
# Provision the local GitHub Actions runner inside the Lima VM.
#
# Runs inside the guest as root. Copy it in — with the vm/guest/ helpers
# beside it, which it installs from its own directory — and run it; see
# docs/runbook.md for the full sequence:
#
#   limactl copy vm/provision.sh homefield:/tmp/provision.sh
#   limactl copy -r vm/guest homefield:/tmp/guest
#   printf 'RUNNER_TOKEN=%s\n' "$TOKEN" |
#     limactl shell homefield sudo RUNNER_URL=https://github.com/<org> \
#       bash /tmp/provision.sh
#
# Settings, as environment variables (after `sudo`, as above):
#   RUNNER_URL    where to register: https://<host>/<org>, or a repository
#                 URL, on a GitHub host (github.com, a GitHub Enterprise
#                 Server, or a GHE.com subdomain). Required to register or
#                 move; not needed to re-run on a runner that is already
#                 registered.
#   RUNNER_LABEL  the custom label workflows route on (default homefield-ci). Must
#                 match routing-guard's `label` input and the label in every
#                 inline expression.
#   RUNNER_NAME   default: the guest's hostname (lima-<instance>), which is the
#                 same on every Mac; give each runner its own name in the scope.
#                 A name that is already registered there is refused ("A
#                 runner exists with the same name"); remove that registration
#                 first (runners page, or `bin/homefield install --replace`).
#   RUNNER_GROUP  org runner group to join (default homefield-ci).
#   RUNNER_EXTRA_PACKAGES
#                 apt packages to install on top of the base set, space-
#                 separated. Saved in the guest, so later runs keep them
#                 without passing it again; setting it replaces the saved
#                 list, and setting it empty clears it (nothing is removed).
#   RUNNER_DNS    DNS servers for the guest, as IP addresses separated by
#                 spaces, asked instead of the Mac's resolver. Off by default.
#                 Saved in the guest: a later run without it keeps them, and
#                 setting it empty goes back to the Mac's resolver. The IPv4
#                 ones are Docker's too (daemon.json). See docs/runbook.md,
#                 "DNS in the VM", for what it costs.
#   RUNNER_JOB_CLEANUP
#                 1 adds the runner's job-completed hook: after every job,
#                 /usr/local/sbin/homefield-job-cleanup removes stopped
#                 containers, unused custom networks, the job's build state
#                 under _work and /tmp scratch, keeping image and BuildKit
#                 caches warm. 0 takes the hook back out. Saved in the guest
#                 like RUNNER_EXTRA_PACKAGES: a later run without it keeps
#                 the last value. Off by default; the daily cleanup timer
#                 runs either way.
# Tools apt does not have go in hooks: /etc/homefield/provision.d/*.sh, run
# as root in name order after the packages. See docs/runbook.md, "Adding
# tools".
# Name, label and group are read only at registration. To change the label
# later, edit the runner's labels on GitHub (runners page or REST API); to
# change the name or group, remove the runner and register it again
# (docs/runbook.md). Re-running with new values changes nothing.
#
# Tokens arrive on stdin, one KEY=VALUE per line (RUNNER_TOKEN, and
# RUNNER_REMOVE_TOKEN for a move), and nowhere else. A token on a command line
# is in /proc/<pid>/cmdline, which every user in the guest can read, including
# the `runner` user CI jobs run as, and an org registration token lets whoever
# holds it register a rogue runner for up to an hour. From stdin the token only
# lives in this root process and reaches config.sh through its environment
# (/proc/<pid>/environ is readable by the owner alone). A job that is running
# now cannot see it: a first registration has no service yet, and a move stops
# the service before anything else and refuses to start while a job is
# running. But a job that ran earlier can: jobs run as `runner`, which has
# passwordless sudo and the `docker` group, so a root process a job left
# behind (a restart-always container, a unit, a cron entry) can read this
# process's environment. The check below therefore refuses a token in any VM
# that has run jobs ($RUNNER_HOME/_work exists): a token only ever goes into
# a VM that has not run one, which a fresh install or a re-register after
# `bin/homefield reset` (which deletes the VM) gives.
#
# The registration token is a one-hour token, not a credential the runner
# keeps: config.sh exchanges it for the runner's own identity. Idempotent:
# re-running upgrades packages and skips registration if already registered.
#
# Scope: an organization URL lets one runner serve every repository its runner
# group allows (docs/runbook.md, "Runner group"). A repository URL gives a
# runner scoped to that one repository.
#
# Moving an existing runner (repo -> org, or to another org): a VM that has
# run jobs cannot be moved in place (the tokens above), so a move is a fresh
# registration: `bin/homefield reset --instance <name>` (deregisters, deletes
# the VM), then `bin/homefield install --url <new scope>`.
#
# `bash provision.sh ensure-service [--start]` does only one thing: gives a
# registered runner its systemd service back, whatever an svc.sh install or
# uninstall left half done, and with --start starts it. bin/homefield
# uninstall copies this script in and runs that when deregistering fails.
#
# `bash provision.sh set-dns` applies RUNNER_DNS to the guest and nothing else;
# Docker gets the servers from the next full run.
set -euo pipefail

# The guest helpers this script installs live beside it (vm/guest/, staged by
# bin/homefield next to provision.sh): each one reviewable, diffable and
# lintable on its own. ensure-service must not need them — the
# uninstall path stages this script alone — so the early exit below stays
# above the first install.
script_dir="$(cd "$(dirname "$0")" && pwd)"

RUNNER_VERSION="2.338.0"
RUNNER_SHA256="628b4a7258487b80c1d3c221095a7ded349f5ae0175fd3dfab708d07428f041b"
RUNNER_URL="${RUNNER_URL:-}"
RUNNER_NAME="${RUNNER_NAME:-$(hostname)}"
RUNNER_LABEL="${RUNNER_LABEL:-homefield-ci}"
RUNNER_EPHEMERAL="${RUNNER_EPHEMERAL:-0}"
# RUNNER_PREPARE_ONLY=1 provisions everything but the registration: packages,
# hooks, sudoers, the runner binary, the timers. It is how install --reset-vm
# builds the VM a base is cloned from: the base must be unregistered (a clone
# of a registered VM inherits its registration, and the clone's listener then
# never reaches "Listening for Jobs"), so the working VM is provisioned in
# this mode first, cloned to <instance>-base while stopped, and registered
# afterwards by the normal flow. Re-running it on a prepared VM is safe.
RUNNER_PREPARE_ONLY="${RUNNER_PREPARE_ONLY:-0}"
prepare=0
[ "$RUNNER_PREPARE_ONLY" = "1" ] && prepare=1
# Org registrations join the runner group that limits which repositories may
# use the runner (docs/runbook.md, "Runner group"). Without one the runner
# lands in Default, usable by every repository in the organization. Runner
# groups do not exist for a repository-scoped runner, so none is passed there.
if [[ "$RUNNER_URL" =~ ^https://[A-Za-z0-9_.-]+/[^/]+/?$ ]]; then
  RUNNER_GROUP="${RUNNER_GROUP:-homefield-ci}"
else
  RUNNER_GROUP=""
fi
# RUNNER_LABEL is the label the workflows route on. The others are GitHub's
# defaults for this platform, repeated so the list is explicit. It must be a
# single custom label: a comma would smuggle in extra labels. It must not be a
# GitHub default label or a hosted image name either, because GitHub gives a
# job any runner whose labels are a superset of the request: a runner labelled
# `ubuntu-latest` would take every plain `runs-on: ubuntu-latest` job in the
# organization, with none of the expression's guards. routing_guard.py
# applies the same rule to its `label` input; keep the two in step.
if ! [[ "$RUNNER_LABEL" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "provision.sh: RUNNER_LABEL must be one label of letters, digits, '.', '_' or '-'" >&2
  exit 1
fi
label_lc="$(printf '%s' "$RUNNER_LABEL" | tr '[:upper:]' '[:lower:]')"
if [[ "$label_lc" =~ ^(self-hosted|linux|windows|macos|ubuntu|x64|x86|arm|arm64)$ ]] ||
  [[ "$label_lc" =~ ^(ubuntu|windows|macos)- ]]; then
  echo "provision.sh: RUNNER_LABEL must be a custom label, not a GitHub default label or hosted image name ($RUNNER_LABEL)" >&2
  exit 1
fi
RUNNER_LABELS="self-hosted,linux,arm64,${RUNNER_LABEL}"
if [ -n "$RUNNER_URL" ] && ! [[ "$RUNNER_URL" =~ ^https://[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)?/?$ ]]; then
  echo "provision.sh: RUNNER_URL must be https://<host>/<org> or https://<host>/<owner>/<repo> (a GitHub host: github.com, a GitHub Enterprise Server, or a GHE.com subdomain), got: $RUNNER_URL" >&2
  exit 1
fi
# RUNNER_NAME and RUNNER_GROUP reach config.sh and the group API as single
# argv elements, so this is not injection; the check makes a bad value fail
# here, locally, instead of as a round-trip to GitHub with a confusing error.
name_re='^[A-Za-z0-9._ -]+$'
if ! [[ "$RUNNER_NAME" =~ $name_re ]]; then
  echo "provision.sh: RUNNER_NAME must be letters, digits, '.', '_', ' ' or '-', got: $RUNNER_NAME" >&2
  exit 1
fi
# A runner group's name may carry spaces (the host creates and finds them:
# tests/runner-group.sh), so the validation allows them too.
group_re='^[A-Za-z0-9._ -]+$'
if [ -n "$RUNNER_GROUP" ] && ! [[ "$RUNNER_GROUP" =~ $group_re ]]; then
  echo "provision.sh: RUNNER_GROUP must be letters, digits, '.', '_', ' ' or '-', got: $RUNNER_GROUP" >&2
  exit 1
fi
# Debian package names, checked before anything runs; the names reach
# apt-get as arguments, so an option (`-o ...`) must not get through either.
# Space-separated on one line: `read` stops at a newline, so a multi-line
# value would silently lose everything after its first line.
if [[ "${RUNNER_EXTRA_PACKAGES:-}" == *$'\n'* ]]; then
  echo "provision.sh: RUNNER_EXTRA_PACKAGES: separate packages with spaces, on one line" >&2
  exit 1
fi
# check_packages <where> <name>...: the same rule for the saved list below.
check_packages() {
  local where="$1" pkg
  shift
  for pkg in "$@"; do
    if ! [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ ]]; then
      echo "provision.sh: ${where}: not a package name: $pkg" >&2
      exit 1
    fi
  done
}
read -ra requested_packages <<<"${RUNNER_EXTRA_PACKAGES:-}"
check_packages RUNNER_EXTRA_PACKAGES ${requested_packages[@]+"${requested_packages[@]}"}
# Addresses only: systemd-resolved skips an entry it cannot parse with no more
# than a journal line, which would leave the old resolver in use.
if [[ "${RUNNER_DNS:-}" == *$'\n'* ]]; then
  echo "provision.sh: RUNNER_DNS: separate addresses with spaces, on one line" >&2
  exit 1
fi
read -ra dns_servers <<<"${RUNNER_DNS:-}"
if [ ${#dns_servers[@]} -gt 0 ] &&
  ! python3 -c 'import ipaddress, sys; [ipaddress.ip_address(a) for a in sys.argv[1:]]' "${dns_servers[@]}" 2>/dev/null; then
  echo "provision.sh: RUNNER_DNS must be IP addresses separated by spaces, got: $RUNNER_DNS" >&2
  exit 1
fi
# The job-completed hook is a switch, not a list: only 1 or 0 is meaningful,
# and anything else would be read as off below without saying so.
if [ -n "${RUNNER_JOB_CLEANUP+set}" ] && [ "$RUNNER_JOB_CLEANUP" != "1" ] && [ "$RUNNER_JOB_CLEANUP" != "0" ]; then
  echo "provision.sh: RUNNER_JOB_CLEANUP must be 1 or 0, got: $RUNNER_JOB_CLEANUP" >&2
  exit 1
fi
CONFIG_DIR="/etc/homefield"
RUNNER_USER="runner"
RUNNER_HOME="/opt/actions-runner"

if [ "$(id -u)" -ne 0 ]; then
  echo "provision.sh: run as root (sudo)" >&2
  exit 1
fi

# ── Runner service ──────────────────────────────────────────────────────────
# ensure_service [--start]: the one place that gives a registered runner its
# systemd service (#83, #99). Called after registration on every run, when a
# move is rolled back, and by bin/homefield uninstall (ensure-service below)
# when deregistering fails after svc.sh uninstall began.
#
# svc.sh uninstall disables the unit, deletes its file, then deletes .service;
# svc.sh install writes .service last and refuses a unit file that exists.
# Either can stop partway. A unit file and the .service naming it means the
# service is there, at most disabled by a cut-off uninstall, so it is enabled.
# Anything else is reinstalled cleanly: a leftover unit file (its name is the
# one svc.sh has baked in) is removed first, since a cut-off install may not
# have finished it.
ensure_service() {
  local start=0 unit="" baked rc=0
  # A typo typed by hand (--strt) must not repair without starting, silently.
  case "$#:${1:-}" in
    0:) ;;
    1:--start) start=1 ;;
    *)
      echo "provision.sh: ensure-service takes only --start, got: $*" >&2
      return 2
      ;;
  esac
  if [ -f "$RUNNER_HOME/.service" ]; then
    unit="$(cat "$RUNNER_HOME/.service")"
  fi
  if [ -n "$unit" ] && [ -f "/etc/systemd/system/$unit" ]; then
    if ! systemctl enable "$unit"; then
      echo "provision.sh: could not enable ${unit}" >&2
      rc=1
    fi
  else
    if ! baked="$(sed -n 's/^SVC_NAME="\(.*\)"$/\1/p' "$RUNNER_HOME/svc.sh" | tr ' ' _)"; then
      echo "provision.sh: could not read the service name from svc.sh" >&2
      return 1
    fi
    if [ -n "$baked" ] && [ -f "/etc/systemd/system/$baked" ]; then
      echo "provision.sh: replacing ${baked}, left half done by svc.sh"
      if ! systemctl disable "$baked"; then
        echo "provision.sh: could not disable ${baked}" >&2
      fi
      if ! rm -f "/etc/systemd/system/$baked" || ! systemctl daemon-reload; then
        echo "provision.sh: could not remove ${baked}" >&2
        return 1
      fi
    fi
    rm -f "$RUNNER_HOME/.service"
    if ! (cd "$RUNNER_HOME" && ./svc.sh install "$RUNNER_USER"); then
      echo "provision.sh: could not install the runner service" >&2
      return 1
    fi
    unit="$(cat "$RUNNER_HOME/.service")"
  fi
  if [ "$start" = 1 ] && ! systemctl start "$unit"; then
    echo "provision.sh: could not start ${unit}" >&2
    rc=1
  fi
  return "$rc"
}
if [ "${1:-}" = ensure-service ]; then
  shift
  ensure_service "$@"
  exit
fi

# ── On exit ─────────────────────────────────────────────────────────────────
# The run's one EXIT trap. It removes the temp files in tmp_files, and when
# the run fails it calls on_failure: the step that puts back what the run had
# stopped or changed at that point. A step arms the next one by setting
# on_failure, and disarms it with on_failure="", so no step can drop another's
# temp files by replacing the trap.
tmp_files=()
on_failure=""
on_exit() {
  local rc=$?
  # Best effort: a recovery command that fails (even an echo to a closed
  # terminal) must not skip the rest of it, or the cleanup below.
  if [ "$rc" -ne 0 ] && [ -n "$on_failure" ]; then
    "$on_failure" || true
  fi
  rm -f ${tmp_files[@]+"${tmp_files[@]}"}
}
trap on_exit EXIT
# A signal exits like a failure: bash alone would run on_exit with whatever
# status the last command had, 0 included, and skip on_failure.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# new_tmp [template]: sets tmp to a new temp file, which is removed on exit.
# Each caller copies tmp straight away.
new_tmp() {
  tmp="$(mktemp "$@")"
  tmp_files+=("$tmp")
}

# ── Runner settings ─────────────────────────────────────────────────────────
# The scope the runner is registered at now, from its own config (a JSON file
# written with a BOM, hence utf-8-sig).
# Prints the named settings, one per line: a name may contain spaces.
runner_setting() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8-sig")); print(*(d.get(k, "") for k in sys.argv[2:]), sep="\n")' \
    "$RUNNER_HOME/.runner" "$@"
}
registered_url() { runner_setting gitHubUrl; }

# ── DNS servers ─────────────────────────────────────────────────────────────
# The guest's only resolver is Lima's gateway, so it inherits whatever the
# Mac's network answers, a filtering router included (#345). RUNNER_DNS sends
# every name to the given servers instead (Domains=~.), except names under the
# link's own search domains. Opt-in, because a name only the Mac's network
# knows then stops resolving. The drop-in is also the saved setting: a run
# without RUNNER_DNS leaves it alone.
dns_dropin="/etc/systemd/resolved.conf.d/50-homefield.conf"
dns_had=""
dns_next_failure=""
# dns_put <content>: the drop-in with that content, or none when it is empty.
dns_put() {
  if [ -n "$1" ]; then
    install -d -m 755 "${dns_dropin%/*}"
    printf '%s\n' "$1" >"$dns_dropin"
    chmod 644 "$dns_dropin"
  else
    rm -f "$dns_dropin"
  fi
  systemctl restart systemd-resolved
}
# dns_undo: the on_failure step while new servers are unproven, a cut-off run
# included. Then whatever step was armed before it.
dns_undo() {
  echo "provision.sh: putting the previous DNS setting back" >&2
  dns_put "$dns_had" || true
  [ -z "$dns_next_failure" ] || "$dns_next_failure"
}
# dns_resolves <host>: whether jobs would get an IPv4 address for it. The
# system's own lookup, so /etc/hosts counts and an address is its own answer.
# A blocker's 0.0.0.0 or 127.x is not one. Retried, because resolved may have
# only just restarted.
dns_resolves() {
  local try
  for try in 1 2 3; do
    [ "$try" = 1 ] || sleep 2
    if timeout 10 getent ahostsv4 "$1" | grep -Evq '^(0|127)[.]'; then return 0; fi
  done
  return 1
}
# apply_dns: RUNNER_DNS into the drop-in. Servers are proved on every run that
# names them, not only when they change: a killed run may have left them.
apply_dns() {
  local want="" url="$RUNNER_URL" host name
  if [ ${#dns_servers[@]} -gt 0 ]; then
    want="# Written by HomeField's provision.sh (RUNNER_DNS); a later run replaces it.
[Resolve]
DNS=${dns_servers[*]}
Domains=~."
  fi
  dns_had=""
  [ ! -f "$dns_dropin" ] || dns_had="$(cat "$dns_dropin")"
  dns_next_failure="$on_failure"
  if [ "$want" != "$dns_had" ]; then
    on_failure=dns_undo
    dns_put "$want"
  fi
  if [ -n "$want" ]; then
    # The names this runner cannot work without: github.com serves the runner
    # binary, and the registration's host is where it takes jobs from.
    if [ -z "$url" ] && [ -f "$RUNNER_HOME/.runner" ]; then
      url="$(registered_url)"
    fi
    host="${url#https://}"
    host="${host%%/*}"
    for name in github.com "${host:-github.com}"; do
      if ! dns_resolves "$name"; then
        echo "provision.sh: RUNNER_DNS: ${name} does not resolve through ${dns_servers[*]}" >&2
        exit 1
      fi
    done
  fi
  on_failure="$dns_next_failure"
}
# ── Docker's DNS servers ────────────────────────────────────────────────────
# On its own, Docker gives a container every server resolved knows, Lima's
# gateway last. musl (Alpine) asks them all at once and takes the first answer,
# so the gateway's "no such name" won (#367), in `docker build` too. Docker's own
# `dns` setting replaces that list.
docker_conf="/etc/docker/daemon.json"
docker_dns_ours="$CONFIG_DIR/docker-dns"  # the servers this script put there
# The servers of a change Docker was not restarted for yet. A run killed in
# between leaves it, and the next one finishes the change.
docker_dns_pending="$CONFIG_DIR/docker-dns.pending"
docker_conf_had=""
docker_dns_had=""
docker_next_failure=""
# docker_dns_record <servers>: what is ours in daemon.json now, or nothing.
docker_dns_record() {
  if [ -n "$1" ]; then echo "$1" >"$docker_dns_ours"; else rm -f "$docker_dns_ours"; fi
}
# docker_conf_put <file>: daemon.json with that content, or none when it is
# empty. By rename: a cut-off write would leave Docker a file it cannot read.
docker_conf_put() {
  local real="$docker_conf"
  if [ ! -s "$1" ]; then
    rm -f "$docker_conf"
    return
  fi
  install -d -m 755 "${docker_conf%/*}"
  [ ! -L "$real" ] || real="$(readlink -f "$real")"
  new_tmp "$real.XXXXXX"
  if [ -f "$real" ]; then cp -p "$real" "$tmp"; else chmod 644 "$tmp"; fi
  # Chained: set -e is off when this puts the old file back.
  cat "$1" >"$tmp" && sync "$tmp" && mv -f "$tmp" "$real"
}
# docker_restart: reset-failed, because systemd refuses a unit that was started
# a few times in a row, by a hook for example.
docker_restart() {
  systemctl reset-failed docker || true
  systemctl restart docker && rm -f "$docker_dns_pending"
}
# docker_dns_revert: the files as they were, and Docker started on them.
docker_dns_revert() {
  echo "provision.sh: putting Docker's previous settings back" >&2
  docker_conf_put "$docker_conf_had"
  docker_dns_record "$docker_dns_had"
  docker_restart || {
    echo "provision.sh: could not restart Docker; see journalctl -u docker" >&2
    return 1
  }
}
# docker_dns_undo: the on_failure step for a run cut off during the change.
docker_dns_undo() {
  docker_dns_revert || true
  [ -z "$docker_next_failure" ] || "$docker_next_failure"
}
# docker_dns_plan <daemon.json> <new> <old> <ours> <pending> <servers>: prints a
# verdict and the servers wanted, and writes the new file and the one to go back
# to (empty: no file). A function, not a here-document inside $( ), where bash
# 3.2 (the tests on macOS) misreads an apostrophe.
docker_dns_plan() {
  python3 - "$@" <<'PY'
import ipaddress, json, os, sys
conf, out, back, ours, pending, servers = sys.argv[1:]
def usable(s):
    try:
        a = ipaddress.ip_address(s)
    except ValueError:  # 1.1.1.1:5353, which resolved takes and Docker does not
        return False
    return a.version == 4 and not a.is_loopback and not a.is_unspecified
def write(path, d):
    with open(path, "w", encoding="utf-8") as f:
        if d:
            f.write(json.dumps(d, indent=2, ensure_ascii=False) + "\n")
# 1.1.1.1#name is resolved's too: the name is for DNS over TLS.
want = [s for s in dict.fromkeys(s.split("#")[0] for s in servers.split()) if usable(s)]
raw = open(conf, "rb").read() if os.path.exists(conf) else b""
try:
    text = raw.decode("utf-8-sig")
    d = json.loads(text) if text.strip() else {}
except ValueError:
    d = None
if not isinstance(d, dict):
    print("unreadable" if want or ours else "none")
    sys.exit()
now = d.get("dns")
if now is not None and now not in (ours.split(), pending.split()[1:]):
    print("theirs" if want and now != want else "theirs-too")
    sys.exit()
rest = {k: v for k, v in d.items() if k != "dns"}
if (now or []) == want and not pending:
    print(" ".join(["same"] + want))
    sys.exit()
write(out, {**rest, "dns": want} if want else rest)
if pending:  # Docker never ran with this one: going back is without it
    write(back, rest)
else:
    open(back, "wb").write(raw)
print(" ".join(["change"] + want))
PY
}
# sync_docker_dns: the guest's own servers into daemon.json, on every full run,
# so a VM set up before this, or by set-dns, gets them. Those are --dns's and
# any in the user's resolved.conf files, as resolved itself adds them up: what
# containers got before, less the gateway. Every other key is kept, and so is a
# `dns` this script did not write. IPv4 only: containers on the default bridge
# have no IPv6, and a list of nothing else would leave them without DNS. No
# loopback either: in a container that is the container. Docker is restarted
# only for a change; it does not reload `dns`.
sync_docker_dns() {
  local servers="" pending="" verdict next new f files=()
  if [ -f "$dns_dropin" ]; then
    for f in "${dns_dropin%/*/*}/resolved.conf" "${dns_dropin%/*}"/*.conf; do
      [ ! -f "$f" ] || files+=("$f")
    done
    # An empty DNS= clears the servers before it.
    servers="$(awk '/^[ \t]*DNS[ \t]*=/ { sub(/^[^=]*=[ \t]*/, ""); l = ($0 == "") ? "" : l " " $0 } END { print l }' "${files[@]}")"
  fi
  docker_dns_had=""
  [ ! -f "$docker_dns_ours" ] || docker_dns_had="$(cat "$docker_dns_ours")"
  if [ -f "$docker_dns_pending" ]; then pending="pending $(cat "$docker_dns_pending")"; fi
  new_tmp
  next="$tmp"
  new_tmp
  docker_conf_had="$tmp"
  verdict="$(docker_dns_plan "$docker_conf" "$next" "$docker_conf_had" "$docker_dns_had" "$pending" "$servers")"
  new="${verdict#* }"
  [ "$new" != "$verdict" ] || new=""
  case "$verdict" in
    none) return 0 ;;
    same*)
      docker_dns_record "$new"
      return 0
      ;;
    theirs*)
      # Not ours any more, whatever was recorded.
      docker_dns_record ""
      rm -f "$docker_dns_pending"
      [ "$verdict" != theirs ] ||
        echo "provision.sh: ${docker_conf} has a dns setting of its own; containers keep using it, not the DNS servers of this VM" >&2
      return 0
      ;;
    unreadable)
      echo "provision.sh: ${docker_conf} is not a JSON object; left alone, so containers do not follow the DNS servers of this VM" >&2
      return 0
      ;;
  esac
  [ -z "$pending" ] || docker_dns_had=""
  docker_next_failure="$on_failure"
  on_failure=docker_dns_undo
  echo "$new" >"$docker_dns_pending"
  sync "$docker_dns_pending"
  docker_conf_put "$next"
  docker_dns_record "$new"
  echo "provision.sh: restarting Docker with the DNS servers for containers: ${new:-the ones of this VM}"
  if ! docker_restart; then
    # Such as a --dns flag of the user's on dockerd, which it does not take
    # together with the setting. Docker worked before, so go on with that.
    on_failure="$docker_next_failure"
    docker_dns_revert
    echo "provision.sh: Docker did not start with the dns setting (journalctl -u docker says why); containers do not follow the DNS servers of this VM" >&2
    return 0
  fi
  on_failure="$docker_next_failure"
}

# `bash provision.sh set-dns` does only the guest's part. bin/homefield install
# runs it first, with no token: servers that do not work are refused while the
# VM can still be installed again.
if [ "${1:-}" = set-dns ]; then
  apply_dns
  exit
fi

# The saved package list, read here, before anything is stopped, so that a
# bad one fails the run while nothing has changed. One or more names per line,
# as written below or edited by hand; blank lines and spaces are fine. Written
# by root only, but the names reach apt-get as arguments all the same.
saved_packages=()
if [ -z "${RUNNER_EXTRA_PACKAGES+set}" ] && [ -f "$CONFIG_DIR/extra-packages" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    read -ra words <<<"$line"
    saved_packages+=(${words[@]+"${words[@]}"})
  done <"$CONFIG_DIR/extra-packages"
  check_packages "$CONFIG_DIR/extra-packages" ${saved_packages[@]+"${saved_packages[@]}"}
fi

# The saved job-cleanup switch, read here for the same reason: a bad value
# fails the run while nothing has changed. The file holds one line, 1 or 0,
# written by the run that set RUNNER_JOB_CLEANUP (below, after the runner's
# .env carries the switch). Absent means off: the feature is opt-in.
saved_job_cleanup=""
if [ -z "${RUNNER_JOB_CLEANUP+set}" ] && [ -f "$CONFIG_DIR/job-cleanup" ]; then
  IFS= read -r saved_job_cleanup <"$CONFIG_DIR/job-cleanup" || saved_job_cleanup=""
  if [ "$saved_job_cleanup" != "1" ] && [ "$saved_job_cleanup" != "0" ]; then
    echo "provision.sh: $CONFIG_DIR/job-cleanup must hold 1 or 0, got: $saved_job_cleanup" >&2
    exit 1
  fi
fi
job_cleanup="${saved_job_cleanup:-0}"
if [ -n "${RUNNER_JOB_CLEANUP+set}" ]; then
  job_cleanup="$RUNNER_JOB_CLEANUP"
fi

# ── Tokens ──────────────────────────────────────────────────────────────────
if [ -n "${RUNNER_TOKEN:-}${RUNNER_REMOVE_TOKEN:-}" ]; then
  echo "provision.sh: pass tokens on stdin, not in the environment or on the" \
       "command line (see the header of this script)" >&2
  exit 1
fi
RUNNER_TOKEN=""
RUNNER_REMOVE_TOKEN=""
if [ ! -t 0 ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      RUNNER_TOKEN=*) RUNNER_TOKEN="${line#RUNNER_TOKEN=}" ;;
      RUNNER_REMOVE_TOKEN=*) RUNNER_REMOVE_TOKEN="${line#RUNNER_REMOVE_TOKEN=}" ;;
      "") ;;
      *) echo "provision.sh: ignoring an unrecognised line on stdin" >&2 ;;
    esac
  done
fi

# A token reaches config.sh through this process's environment, and a VM that
# has run jobs may hold a root process the job left behind (jobs run as
# `runner`, which has passwordless sudo and the docker group; the VM is not
# reset between jobs). Such a process can read this process's environment
# from /proc/<pid>/environ — so a token only goes into a VM with no _work,
# which is what a fresh install or a re-register after `bin/homefield reset`
# (which deletes the VM) gives. _work is created by the first job and kept by
# every cleanup hook, so its presence is the marker for "has run jobs".
if [ -n "$RUNNER_TOKEN$RUNNER_REMOVE_TOKEN" ] && [ -d "$RUNNER_HOME/_work" ]; then
  echo "provision.sh: this VM has run jobs ($RUNNER_HOME/_work exists), so a registration or" \
       "removal token must not go into it: a root process a job left behind could read it" \
       "from this process's environment. Re-register on a fresh VM:" \
       "bin/homefield reset --instance <name>, then bin/homefield install." >&2
  exit 1
fi

# config.sh reads `--token` from ACTIONS_RUNNER_INPUT_TOKEN when the flag is
# absent, which keeps the token off its command line. --preserve-env passes
# just that one variable through sudo.
runner_config() {
  local token="$1"
  shift
  ACTIONS_RUNNER_INPUT_TOKEN="$token" \
    sudo --preserve-env=ACTIONS_RUNNER_INPUT_TOKEN -u "$RUNNER_USER" \
    "$RUNNER_HOME/config.sh" "$@"
}

REREG_BACKUP_DIR=""
REREG_HAD_REG=0
REREG_WAS_ACTIVE=0
REREG_CONFIG_DONE=0
re_register_restore() {
  local rf
  [ -n "$REREG_BACKUP_DIR" ] && [ -d "$REREG_BACKUP_DIR" ] || return 0
  if [ "$REREG_CONFIG_DONE" = "0" ]; then
    for rf in .runner .credentials .credentials_rsaparams .env; do
      if [ -f "$REREG_BACKUP_DIR/$rf" ]; then
        cp -p "$REREG_BACKUP_DIR/$rf" "$RUNNER_HOME/$rf" || true
      fi
    done
    if [ "$REREG_HAD_REG" = "1" ]; then
      if [ "$REREG_WAS_ACTIVE" = "1" ]; then
        ensure_service --start >/dev/null 2>&1 || true
      else
        ensure_service >/dev/null 2>&1 || true
      fi
    fi
  fi
  rm -rf "$REREG_BACKUP_DIR" || true
  REREG_BACKUP_DIR=""
}

# re_register_env_line <line> <add|drop>: makes the runner's .env carry
# <line> (add) or not carry it (drop), through a temp file removed on every
# way out — including a failed install, which under set -e would otherwise
# exit between the mktemp and the rm and leave the file behind (the leak the
# EXIT trap could not clean, because the file was never in tmp_files).
re_register_env_line() {
  local line="$1" want="$2" env_new="" present=0
  if grep -qx "$line" "$RUNNER_HOME/.env" 2>/dev/null; then
    present=1
  fi
  if [ "$want" = add ] && [ "$present" = 1 ]; then
    return 0
  fi
  if [ "$want" = drop ] && [ "$present" = 0 ]; then
    return 0
  fi
  env_new="$(mktemp)" || return 1
  if [ -f "$RUNNER_HOME/.env" ]; then
    grep -v "^${line%%=*}=" "$RUNNER_HOME/.env" >"$env_new" || [ $? = 1 ]
  fi
  if [ "$want" = add ]; then
    printf '%s\n' "$line" >>"$env_new"
  fi
  if install -o "$RUNNER_USER" -g "$RUNNER_USER" -m 644 "$env_new" "$RUNNER_HOME/.env"; then
    rm -f "$env_new"
    return 0
  fi
  rm -f "$env_new"
  return 1
}

re_register() {
  [ -n "$RUNNER_URL" ] || { echo "provision.sh: re-register needs RUNNER_URL" >&2; return 1; }
  [ -n "$RUNNER_TOKEN" ] || { echo "provision.sh: re-register needs RUNNER_TOKEN on stdin" >&2; return 1; }
  if pgrep -f "[R]unner.Worker" >/dev/null 2>&1; then
    echo "provision.sh: a job is running; refusing re-register" >&2
    return 1
  fi
  local old_svc="" f
  REREG_BACKUP_DIR="$(mktemp -d)"
  REREG_HAD_REG=0
  REREG_WAS_ACTIVE=0
  REREG_CONFIG_DONE=0
  for f in .runner .credentials .credentials_rsaparams .env; do
    if [ -f "$RUNNER_HOME/$f" ]; then
      cp -p "$RUNNER_HOME/$f" "$REREG_BACKUP_DIR/$f"
      [ "$f" != ".runner" ] || REREG_HAD_REG=1
    fi
  done
  # The re-register's own EXIT trap, chained onto the run's: on_exit runs
  # first, so its $? is the script's exit status, and the run's temp files
  # and on_failure survive the re-register; the restore follows. The check
  # is here at set time, not in the trap, so on_exit stays the trap's first
  # command. A standalone re_register (the tests call it without the run
  # around it) has no on_exit; the trap is the restore alone there.
  if [ "$(type -t on_exit)" = "function" ]; then
    trap 'on_exit; re_register_restore' EXIT
  else
    trap re_register_restore EXIT
  fi

  if [ -f "$RUNNER_HOME/.service" ]; then
    old_svc="$(cat "$RUNNER_HOME/.service" 2>/dev/null)" || true
    if [ -n "$old_svc" ] && systemctl is-active --quiet "$old_svc" 2>/dev/null; then
      REREG_WAS_ACTIVE=1
      systemctl stop "$old_svc" || true
    fi
    (cd "$RUNNER_HOME" && ./svc.sh uninstall) >/dev/null 2>&1 || true
  fi

  # A run that died after config.sh but before the service was verified
  # listening leaves the marker behind: the registration exists (on disk and
  # at GitHub), so the next re-register reuses it and retries the service
  # instead of re-running config.sh, which would fail on the runner's
  # already-taken name. The marker is not what wedges a VM: only a fresh
  # clone from the base reaches provisioning again (an in-place re-register
  # is refused, #289), and a clone starts without it. On success the marker
  # is removed below.
  if [ -f "$RUNNER_HOME/.re-register-pending" ] && [ -f "$RUNNER_HOME/.runner" ]; then
    REREG_CONFIG_DONE=1
    RUNNER_TOKEN=""
  else
    rm -f "$RUNNER_HOME/.runner" "$RUNNER_HOME/.credentials" "$RUNNER_HOME/.credentials_rsaparams"
    local group_args=()
    if [ -n "$RUNNER_GROUP" ]; then
      group_args+=(--runnergroup "$RUNNER_GROUP")
    fi
    if ! runner_config "$RUNNER_TOKEN" \
      --unattended \
      --url "$RUNNER_URL" \
      --name "$RUNNER_NAME" \
      --labels "$RUNNER_LABELS" \
      ${group_args[@]+"${group_args[@]}"} \
      --work _work \
      --ephemeral; then
      RUNNER_TOKEN=""
      re_register_restore
      echo "provision.sh: config.sh failed during re-register; restored previous state" >&2
      return 1
    fi
    RUNNER_TOKEN=""
    REREG_CONFIG_DONE=1
    : >"$RUNNER_HOME/.re-register-pending"
    : >"$RUNNER_HOME/.ephemeral"
    chmod 644 "$RUNNER_HOME/.ephemeral"
  fi
  if ! ensure_service; then
    re_register_restore
    return 1
  fi
  local hook_line="ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/sbin/homefield-job-started.sh"
  re_register_env_line "$hook_line" add ||
    { echo "provision.sh: could not add the job-started hook line to the runner's .env" >&2; return 1; }
  # The job-completed hook line follows the switch (RUNNER_JOB_CLEANUP, or
  # the value the run that set it saved): =1 re-adds a line a hand edit lost,
  # =0 takes it back out. The scripts themselves were installed by the run
  # that turned the feature on; re-register does not install them, and only
  # runs on a VM whose install did. The restart below makes the runner read
  # the changed .env.
  hook_line="ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/sbin/homefield-job-cleanup.sh"
  if [ "$job_cleanup" = "1" ]; then
    re_register_env_line "$hook_line" add ||
      { echo "provision.sh: could not add the job-completed hook line to the runner's .env" >&2; return 1; }
  else
    re_register_env_line "$hook_line" drop ||
      { echo "provision.sh: could not remove the job-completed hook line from the runner's .env" >&2; return 1; }
  fi
  if [ -n "${RUNNER_JOB_CLEANUP+set}" ]; then
    printf '%s\n' "$job_cleanup" >"$CONFIG_DIR/job-cleanup"
  fi
  local svc_unit="" i ready=0 since=""
  svc_unit="$(cat "$RUNNER_HOME/.service")"
  since="$(date '+%Y-%m-%d %H:%M:%S')"
  systemctl restart "$svc_unit" || true
  for ((i = 0; i < 30; i++)); do
    if journalctl -u "$svc_unit" --since "$since" --no-pager 2>/dev/null | grep -q "Listening for Jobs"; then
      ready=1
      break
    fi
    systemctl is-active --quiet "$svc_unit" || break
    sleep 1
  done
  if [ "$ready" != "1" ] || { ! systemctl is-active --quiet "$svc_unit" && [ "$(systemctl show -p Result --value "$svc_unit" 2>/dev/null || true)" != "success" ]; }; then
    systemctl stop "$svc_unit" 2>/dev/null || true
    echo "provision.sh: re-registered runner did not start listening for jobs" >&2
    echo "provision.sh: the registration stays (the marker keeps the next attempt reusing it); if the service never comes up, remove the runner on the runners page and delete $RUNNER_HOME/.re-register-pending to force a fresh registration" >&2
    return 1
  fi
  # Back to the run's own EXIT trap: the re-register's restore is done (the
  # backup is removed below), and the run's temp files must still be cleaned
  # on the way out.
  if [ "$(type -t on_exit)" = "function" ]; then
    trap on_exit EXIT
  else
    trap - EXIT
  fi
  rm -f "$RUNNER_HOME/.re-register-pending"
  rm -rf "$REREG_BACKUP_DIR"
  REREG_BACKUP_DIR=""
  echo "provision.sh: ephemeral runner re-registered at ${RUNNER_URL}"
}
if [ "${1:-}" = re-register ]; then
  re_register
  exit
fi

# ── What this run has to do ─────────────────────────────────────────────────
job_running() { pgrep -f "[R]unner.Worker" >/dev/null; }
svc_unit=""
if [ -f "$RUNNER_HOME/.service" ]; then
  svc_unit="$(cat "$RUNNER_HOME/.service")"
fi

# A move is done once the runner is registered at RUNNER_URL. Re-running the
# same command after a later step failed (say, the service did not start) must
# not remove that new registration with a remove token for the *old* scope,
# which would fail and leave the runner offline. So it only moves what has not
# moved yet.
# RUNNER_URL has no default: a guess would register the runner, possibly at
# the wrong organization, and a move compares against it. A prepare-only run
# registers nothing, so it needs neither a URL nor a token.
if [ "$prepare" != 1 ] && [ -z "$RUNNER_URL" ] && { [ "${RUNNER_REREGISTER:-0}" = "1" ] || [ ! -f "$RUNNER_HOME/.runner" ]; }; then
  echo "provision.sh: set RUNNER_URL (https://<host>/<org> or a repository URL on a GitHub host) to register" >&2
  exit 1
fi
move=0
if [ "${RUNNER_REREGISTER:-0}" = "1" ] && [ -f "$RUNNER_HOME/.runner" ]; then
  if [ "$(registered_url)" = "${RUNNER_URL%/}" ]; then
    echo "provision.sh: already registered at ${RUNNER_URL}; skipping re-registration (name and labels unchanged)"
  else
    move=1
  fi
fi
restart_old_on_failure() {
  if [ -n "$svc_unit" ]; then
    echo "provision.sh: move failed before the old registration was removed; restarting ${svc_unit}" >&2
    # The uninstall may have stopped partway; ensure_service puts back what
    # it removed.
    if ! ensure_service --start; then
      echo "provision.sh: the old runner has no working service; run install again" >&2
    fi
  fi
}
if [ "$move" = "1" ]; then
  if [ -z "$RUNNER_REMOVE_TOKEN" ] || [ -z "$RUNNER_TOKEN" ]; then
    echo "provision.sh: a move needs RUNNER_REMOVE_TOKEN and RUNNER_TOKEN on stdin" >&2
    exit 1
  fi
  if job_running; then
    echo "provision.sh: a job is running; move the runner while it is idle" >&2
    exit 1
  fi
  # Stopped before anything else, so no job can start while the tokens exist.
  # Until the old registration is removed below, a failure starts it again.
  # Removing the registration first uninstalls its service, so recovery may
  # need to reinstall the service before starting it.
  if [ -n "$svc_unit" ]; then
    systemctl stop "$svc_unit"
    on_failure=restart_old_on_failure
  fi
elif [ "$prepare" != 1 ] && [ ! -f "$RUNNER_HOME/.runner" ] && [ -z "$RUNNER_TOKEN" ]; then
  echo "provision.sh: first registration needs RUNNER_TOKEN on stdin" >&2
  exit 1
fi

# ── DNS ─────────────────────────────────────────────────────────────────────
# Before the packages: apt needs a resolver that works.
if [ -n "${RUNNER_DNS+set}" ]; then
  apply_dns
fi

# ── Packages ────────────────────────────────────────────────────────────────
# The base set: common tools that ubuntu-latest has and a minimal Ubuntu does
# not, kept small on purpose. Everything else a repository needs goes in
# RUNNER_EXTRA_PACKAGES or a hook, not here. Docker is for job `services:`.
# Compose v2 and buildx are not optional: Ubuntu's docker.io ships without
# either plugin, so `docker compose` and `docker buildx` (which `docker build
# --secret` needs) fail in a job without them. A job can still bring its own
# buildx, as docker/setup-buildx-action does, and that copy wins. dnsutils
# keeps `dig` as on a hosted runner. python3 is also what this script reads
# the runner's config with.
mkdir -p "$CONFIG_DIR/provision.d"
# This run's extras: RUNNER_EXTRA_PACKAGES when set (even empty), else the list
# saved by the last run that set it. Saved only once apt has installed it, so
# a misspelt name or a network failure leaves the saved list as it was.
extra_packages=(${saved_packages[@]+"${saved_packages[@]}"})
if [ -n "${RUNNER_EXTRA_PACKAGES+set}" ]; then
  extra_packages=(${requested_packages[@]+"${requested_packages[@]}"})
fi
export DEBIAN_FRONTEND=noninteractive
# The package lists are refreshed by homefield-maintenance's own `apt-get
# update`, not by Ubuntu's apt-daily timers. Those refresh the lists twice a
# day at random times and hold the lists lock while they do, so a job's
# `sudo apt-get update` then fails at once with "Could not get lock" (#176).
# A GitHub-hosted image turns them off for the same reason. Only the timers
# need disabling: the .service units they start are static. Disabled before
# the first apt run, not after it: on a fresh VM the still-enabled timers
# would race this run for the lists lock (apt waits for it — latency, not
# breakage).
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer
apt-get update -q
apt-get install -y -q \
  ca-certificates curl git jq python3 tar zip unzip dnsutils build-essential \
  docker.io docker-compose-v2 docker-buildx \
  ${extra_packages[@]+"${extra_packages[@]}"}
if [ -n "${RUNNER_EXTRA_PACKAGES+set}" ]; then
  printf '%s\n' ${extra_packages[@]+"${extra_packages[@]}"} >"$CONFIG_DIR/extra-packages"
fi
# A run cut off during a change of Docker's DNS servers may have left it with a
# file it does not start with: settle that first, or no run would get past the
# next line.
[ ! -f "$docker_dns_pending" ] || sync_docker_dns
systemctl enable --now docker

# ── Runner user ─────────────────────────────────────────────────────────────
# Not the Lima login user; the runner is its own user, with its own
# passwordless sudo installed below. Docker group membership is root-equivalent
# inside the guest; the VM, not this user, is the boundary.
if ! id "$RUNNER_USER" >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash "$RUNNER_USER"
fi
usermod -aG docker "$RUNNER_USER"

# ── Hooks ───────────────────────────────────────────────────────────────────
# For tools apt does not have. Each runs as root on every provisioning run, so
# it has to be idempotent, and a failing one stops provisioning here, before
# the runner is installed or upgraded. They run after the runner user exists,
# so a hook can install into its home.
for hook in "$CONFIG_DIR"/provision.d/*.sh; do
  [ -e "$hook" ] || continue
  echo "provision.sh: running hook $hook"
  if ! bash "$hook"; then
    echo "provision.sh: hook $hook failed; stopping before the runner is installed or upgraded" >&2
    exit 1
  fi
done
# After the hooks: one of them may write daemon.json itself.
sync_docker_dns

# ── Runner binary ───────────────────────────────────────────────────────────
# Download and verify *before* touching the running service, so a bad pin or a
# network failure leaves the old runner up. Only then stop it: extracting over
# a running Runner.Listener fails with ETXTBSY, and a running service keeps
# executing the old binary anyway. Stopping cancels any job in progress, so
# upgrade while idle (runbook). From the stop until the service is back and
# listening, any failure starts it again rather than leaving it down, with the
# .env it had if the run changed it; the start block below disarms this once
# the runner is listening.
# restore_runner: the .env the runner had, if this run changed it, then a
# restart. Not `start`: that does nothing to a runner that is still active
# but never reached "Listening for Jobs", which would keep the new .env.
restore_runner() {
  echo "provision.sh: failed after stopping or restarting ${svc_unit}; restarting it as it was" >&2
  if [ -n "${env_prev:-}" ]; then
    install -o "$RUNNER_USER" -g "$RUNNER_USER" -m 644 "$env_prev" "$RUNNER_HOME/.env"
  fi
  systemctl restart "$svc_unit" ||
    echo "provision.sh: could not restart ${svc_unit} (the extraction above may be partial); start it by hand (docs/runbook.md, \"Runner updates\")" >&2
}
mkdir -p "$RUNNER_HOME"
runner_replaced=0
if [ ! -x "$RUNNER_HOME/config.sh" ] || ! grep -qx "$RUNNER_VERSION" "$RUNNER_HOME/.provisioned-version" 2>/dev/null; then
  runner_replaced=1
  new_tmp /tmp/actions-runner.XXXXXX.tar.gz
  tarball="$tmp"
  curl -fsSL --retry 3 --retry-delay 2 -o "$tarball" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-arm64-${RUNNER_VERSION}.tar.gz"
  echo "${RUNNER_SHA256}  ${tarball}" | sha256sum -c -
  restart_old=0
  if [ -n "$svc_unit" ] && systemctl is-active --quiet "$svc_unit"; then
    echo "provision.sh: stopping ${svc_unit} to replace the runner binary"
    systemctl stop "$svc_unit"
    restart_old=1
  fi
  if [ "$restart_old" = "1" ] && [ "$move" != "1" ]; then
    on_failure=restore_runner
  fi
  tar -xzf "$tarball" -C "$RUNNER_HOME"
  rm -f "$tarball"
  "$RUNNER_HOME/bin/installdependencies.sh"
fi
# Only when this run replaced the binary: the tar extracted as root left
# root-owned files. The job-started hook keeps ownership right from here on
# (incrementally, before every job), so a run that only re-checks settings
# does not walk all of _work. The version marker is written only after the
# chown: a run interrupted between extraction and repair (the chown failing
# included) leaves no marker, so the next run re-extracts and repairs,
# instead of finding the marker and skipping the chown forever — a root-owned
# runner home blocks registration, and unwritable extracted files break the
# runner's updates.
if [ "$runner_replaced" = 1 ]; then
  chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_HOME"
  echo "$RUNNER_VERSION" > "$RUNNER_HOME/.provisioned-version"
fi

# ── Runner npm + workspace ownership ────────────────────────────────────────
# Two repairs the runner cannot make itself, run before every job through the
# job-started hook (ACTIONS_RUNNER_HOOK_JOB_STARTED, set in .env below):
#
# npm (#110): the runner updates itself, and the update extracts its new
# externals.<version>/ tree with symlinks followed (actions/runner#2094, open
# since 2022): npm, npx and corepack arrive as regular files holding a copy of
# what the link should point at, and the copy's relative require() then breaks.
# Every JS action that shells out to npm (pnpm/action-setup, ...) dies with
# "Cannot find module '../lib/cli.js'". The official tarball is fine — only
# the self-update flattens — so the repair is to put the three links back. It
# is safe to do narrowly: a regular file that is byte for byte the file the
# link should point at is replaced by the link; anything else is left for a
# human. Then npm itself must run: if it still does not, the hook exits 1,
# which fails the job at "Set up runner" with that message, instead of a
# cryptic error in the job's first step. The runner defers a self-update
# until the running job is done, so the next job's hook always runs after the
# flatten and the job never sees it.
#
# Workspace ownership (#54, actions/runner#434): a `container:` job runs as
# root in its container, with _work mounted in it, so whatever its steps write
# there is owned by root. The next job's checkout runs as runner and fails to
# delete it (EACCES). The hook hands _work back to runner before every job,
# which also covers a container job that was cancelled. That takes root, so
# runner may run this one script, with no arguments, through sudo. It grants
# nothing new: the docker group already makes runner root-equivalent in the
# guest. None of it needs the registration, so it runs before it: a failure
# here must not leave a newly registered runner with no service (#83).
install -m 755 "$script_dir/guest/homefield-workspace-owner" /usr/local/sbin/homefield-workspace-owner
# The runner picks the interpreter by extension, so the hook needs ".sh".
install -m 755 "$script_dir/guest/homefield-job-started.sh" /usr/local/sbin/homefield-job-started.sh
# The job-completed hook (opt-in, RUNNER_JOB_CLEANUP=1): the scripts are
# installed on every run so an upgrade keeps them current, but the runner
# only calls the hook when the .env line below names it. Off, they cost
# nothing; on, they run after every job (vm/guest/homefield-job-cleanup).
install -m 755 "$script_dir/guest/homefield-job-cleanup" /usr/local/sbin/homefield-job-cleanup
install -m 755 "$script_dir/guest/homefield-job-cleanup.sh" /usr/local/sbin/homefield-job-cleanup.sh
# install_sudoers <dest> <rule>: writes the rule to a temp file, has visudo
# check it, and only then installs it at <dest> with mode 440. A rule visudo
# rejects never reaches /etc/sudoers.d, where it would break sudo for everyone.
install_sudoers() {
  local dest="$1" rule="$2"
  new_tmp
  echo "$rule" >"$tmp"
  visudo -cqf "$tmp"
  install -m 440 "$tmp" "$dest"
  rm -f "$tmp"
}
install_sudoers /etc/sudoers.d/homefield-workspace-owner \
  'runner ALL=(root) NOPASSWD: /usr/local/sbin/homefield-workspace-owner ""'
# The job-completed hook gets the same narrow rule for the same reason: the
# hook must not depend on the general grant below. The script takes no
# arguments, and the rule allows exactly it.
install_sudoers /etc/sudoers.d/homefield-job-cleanup \
  'runner ALL=(root) NOPASSWD: /usr/local/sbin/homefield-job-cleanup ""'
# Run it once now, as the hook will: this proves the sudo rule works before
# any job depends on it, fixes what earlier container jobs left, and repairs
# and verifies the runner's npm (#110) — including in a tree the runner
# self-updated in place, which the tar block above only replaces on a version
# bump. A tree it cannot repair fails the provision here, not the first job.
sudo -u "$RUNNER_USER" /usr/local/sbin/homefield-job-started.sh

# ── General passwordless sudo ───────────────────────────────────────────────
# A GitHub-hosted Linux runner's user has passwordless sudo, and a repository
# expects its existing workflow to keep running unchanged after a switch (#176):
# `playwright install --with-deps`, `sudo apt-get install ...` and
# `sudo systemctl ...` are common at job time. This grants the same to `runner`.
# It adds no reach: the docker group already makes `runner` root-equivalent
# inside the guest, so a job could already do anything as root — this only lets
# it use the root it has for those commands instead of failing for a password.
# The VM, not the user, stays the boundary.
#
# A job's `sudo apt-get` must never restart the runner. On Ubuntu, apt's hook
# runs needrestart, and with no restart mode set it restarts services on its
# own, including actions.runner.*.service, which kills the running job. That is
# the failure of homefield#8 again, this time from the job itself (#176).
# `restart = 'l'` only lists what needs a restart. The override_rc line keeps
# the runner's unit out of any restart, whatever mode is asked for. A job that
# sets NEEDRESTART_MODE=a itself gets that mode, except for the runner.
# homefield-maintenance also sets NEEDRESTART_MODE=a, so it still restarts the
# other services (Docker among them); it stops the runner before it upgrades
# and starts it after, so leaving the runner out costs it nothing. The file is
# written before the general rule is installed, so a partial provision never
# leaves general sudo without it. An image without needrestart ignores it.
install -d -m 755 /etc/needrestart/conf.d
cat > /etc/needrestart/conf.d/50-homefield.conf <<'EOF'
# homefield#8, #176: a job's `sudo apt-get` must not restart the runner.
$nrconf{restart} = 'l';
$nrconf{override_rc}{qr(^actions\.runner\.)} = 0;
EOF
# The narrow rule above is kept so the job-started hook does not depend on
# the general grant. While the general rule is present, it adds no restriction:
# any command, with any arguments, already matches the general rule.
install_sudoers /etc/sudoers.d/homefield-runner 'runner ALL=(ALL) NOPASSWD: ALL'
# Prove it as a job will use it: a bad rule must fail the provision here, not
# the job's first `sudo`. The outer sudo is root's; the inner one is judged
# against `runner`'s own rules.
sudo -u "$RUNNER_USER" sudo -n true

# ── Registration + service ──────────────────────────────────────────────────
if [ "$prepare" != 1 ]; then
  if [ "$move" = "1" ]; then
    if [ -f "$RUNNER_HOME/.service" ]; then
      (cd "$RUNNER_HOME" && ./svc.sh uninstall)
    fi
    runner_config "$RUNNER_REMOVE_TOKEN" remove
    # The old registration is gone; the old service must no longer restart.
    on_failure=""
  fi
  if [ ! -f "$RUNNER_HOME/.runner" ]; then
    # A ${RUNNER_GROUP:+--runnergroup "$RUNNER_GROUP"} expansion would split a
    # group name containing a space into two words; build the argument instead,
    # so the name reaches config.sh as one.
    group_args=()
    if [ -n "$RUNNER_GROUP" ]; then
      group_args+=(--runnergroup "$RUNNER_GROUP")
    fi
    # No --replace: it would hand this machine the registration of any runner
    # already using the name, wherever that runs (#52), and it keeps that
    # registration's runner group, ignoring --runnergroup (actions/runner#4091),
    # which could put the runner in Default. A taken name fails here instead.
    local_ephemeral_args=()
    if [ "$RUNNER_EPHEMERAL" = "1" ]; then
      local_ephemeral_args+=(--ephemeral)
    fi
    runner_config "$RUNNER_TOKEN" \
      --unattended \
      --url "$RUNNER_URL" \
      --name "$RUNNER_NAME" \
      --labels "$RUNNER_LABELS" \
      ${group_args[@]+"${group_args[@]}"} \
      ${local_ephemeral_args[@]+"${local_ephemeral_args[@]}"} \
      --work _work
    if [ "$RUNNER_EPHEMERAL" = "1" ]; then
      : >"$RUNNER_HOME/.ephemeral"
      chmod 644 "$RUNNER_HOME/.ephemeral"
    else
      rm -f "$RUNNER_HOME/.ephemeral"
    fi
  fi
  RUNNER_TOKEN=""
  RUNNER_REMOVE_TOKEN=""
  # Straight after registration, with nothing in between that can fail, so a
  # registered runner always gets its service (#83). The .env below is read only
  # when the service starts. Running this again also repairs a service an
  # earlier run or an uninstall left half done.
  ensure_service

  # The runner reads .env (written by config.sh) only when it starts, so a
  # changed .env restarts it below. The previous .env is kept until the runner
  # is back, to restore it if it is not. The job-completed hook line follows
  # the job_cleanup switch computed at the top: =1 adds it, =0 takes it out
  # (the same rule re-register applies, kept in step by hand).
  started_line="ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/sbin/homefield-job-started.sh"
  completed_line="ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/sbin/homefield-job-cleanup.sh"
  env_changed=0
  env_prev=""
  if ! grep -qx "$started_line" "$RUNNER_HOME/.env" 2>/dev/null ||
     { [ "$job_cleanup" = "1" ] && ! grep -qx "$completed_line" "$RUNNER_HOME/.env" 2>/dev/null; } ||
     { [ "$job_cleanup" = "0" ] && grep -qx "$completed_line" "$RUNNER_HOME/.env" 2>/dev/null; }; then
    new_tmp
    env_new="$tmp"
    if [ -f "$RUNNER_HOME/.env" ]; then
      # Set only once the copy is whole: restore_runner may already be armed,
      # and must not put a failed copy over a .env that is still good.
      new_tmp
      cp "$RUNNER_HOME/.env" "$tmp"
      env_prev="$tmp"
      grep -v -e '^ACTIONS_RUNNER_HOOK_JOB_STARTED=' -e '^ACTIONS_RUNNER_HOOK_JOB_COMPLETED=' \
        "$RUNNER_HOME/.env" >"$env_new" || [ $? = 1 ]
    fi
    echo "$started_line" >>"$env_new"
    if [ "$job_cleanup" = "1" ]; then
      echo "$completed_line" >>"$env_new"
    fi
    install -o "$RUNNER_USER" -g "$RUNNER_USER" -m 644 "$env_new" "$RUNNER_HOME/.env"
    rm -f "$env_new"
    env_changed=1
  fi
  # The switch is saved only once the .env carries it, so a failed run leaves
  # the saved value as it was (the same rule the package list follows).
  if [ -n "${RUNNER_JOB_CLEANUP+set}" ]; then
    printf '%s\n' "$job_cleanup" >"$CONFIG_DIR/job-cleanup"
  fi

  svc_unit="$(cat "$RUNNER_HOME/.service")"

  # A runner that fails to come up must fail provisioning: otherwise every CI
  # job queues for 24 h behind a script that reported success. "active" only
  # means the process started, so a (re)started runner must also log
  # "Listening for Jobs", which it does once it has authenticated with GitHub.
  # A runner that was already running and untouched is left alone. One whose
  # .env changed is restarted, which cancels a job in progress, as replacing the
  # binary does (bin/homefield upgrade refuses while a job runs). That restart
  # stops a working runner, so if it does not come back, any failure from here
  # puts the previous .env back and starts the runner again before exiting.
  # Every other path gets here with the runner stopped (first registration, a
  # move, a new runner binary, bin/homefield upgrade). After a new runner
  # binary, restore_runner (above) is still armed for the same; the others
  # have nothing to restore.
  was_active=0
  if systemctl is-active --quiet "$svc_unit"; then
    was_active=1
  fi
  if [ "$env_changed" = "0" ] && [ "$was_active" = "1" ]; then
    echo "provision.sh: ${svc_unit} already running"
  else
    if [ "$was_active" = "1" ]; then
      on_failure=restore_runner
    fi
    since="$(date '+%Y-%m-%d %H:%M:%S')"
    systemctl restart "$svc_unit"
    ready=0
    # The counter is its own name, not `_`: `_` is bash's last-argument
    # variable, and every command in the body resets it, so an arithmetic
    # `for ((_; _ < 60; _++))` would never end (the seq spawn this replaced
    # was the audit bug; the rename is what makes the arithmetic form safe).
    for ((wait_i = 0; wait_i < 60; wait_i++)); do
      if journalctl -u "$svc_unit" --since "$since" --no-pager 2>/dev/null | grep -q "Listening for Jobs"; then
        ready=1
        break
      fi
      systemctl is-active --quiet "$svc_unit" || break
      sleep 1
    done
    if [ "$ready" != "1" ] || { ! systemctl is-active --quiet "$svc_unit" && ! { [ "$RUNNER_EPHEMERAL" = "1" ] && [ "$(systemctl show -p Result --value "$svc_unit" 2>/dev/null || true)" = "success" ]; }; }; then
      journal="$(journalctl -u "$svc_unit" --since "$since" --no-pager 2>&1 || true)"
      printf '%s\n' "$journal" | tail -20
      echo "provision.sh: ${svc_unit} did not reach \"Listening for Jobs\"" >&2
      # The runner's own words, as a hint only (#76).
      if [[ "$journal" == *"registration has been deleted from the server"* ]]; then
        echo "provision.sh: GitHub no longer has this runner's registration (it removes runners that have not connected for more than 14 days); docs/runbook.md, \"Operating several runners\", says how to register it again" >&2
      fi
      exit 1
    fi
    on_failure=""
    echo "provision.sh: ${svc_unit} is listening for jobs"
  fi
fi

# ── Cleanup timer ───────────────────────────────────────────────────────────
# Service containers are removed by the runner after each job, but dangling
# layers, build cache and abandoned _work checkouts accumulate. Daily.
#
# The idle check is not a lock: the runner can pick up a job the moment after
# it. So the prune itself must be safe under a starting job:
#   - No `--all`. Tagged images (postgres:16-alpine, redis:7-alpine) are never
#     removed, so a job that just pulled them keeps them. `until` could not
#     protect them: for images it compares the *build* date, which for an
#     upstream image is long past.
#   - `until=24h` still guards what a job creates. For containers and
#     networks it compares creation time, so anything made by a job that is
#     starting now is too new to prune.
# Tagged images left behind by version bumps are few and small; clear them by
# hand (runbook) rather than racing a job for them.
#
# A workspace is removed only if nothing *inside* it changed for 7 days. The
# top-level directory's own mtime moves only when direct entries change, so
# the checkout reused by every job would look stale after a week of daily use.
install -m 755 "$script_dir/guest/homefield-cleanup" /usr/local/sbin/homefield-cleanup

cat > /etc/systemd/system/homefield-cleanup.service <<'EOF'
[Unit]
Description=Prune Docker and stale runner workspaces
# docker system prune fails noisily when Docker is down, so the unit wants it
# up and runs after it: a guest that came up without Docker starts it here.
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/homefield-cleanup
EOF

cat > /etc/systemd/system/homefield-cleanup.timer <<'EOF'
[Unit]
Description=Daily CI runner cleanup

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
EOF

# ── OS updates ──────────────────────────────────────────────────────────────
# Ubuntu's unattended-upgrades runs at a random time between 06:00 and 07:00
# and restarts whatever it upgrades, plus everything needrestart finds, with
# no regard for the runner. On 2026-09-30 that stopped the runner, containerd
# and Docker in the middle of a job and failed an unrelated snap PR
# (homefield#8). So automatic upgrades are off, and homefield-maintenance
# installs updates instead. It runs only while the runner is idle, and stops
# the runner first, so no job can be caught by a restart during the upgrade.
#
# The idle check and the stop are two steps, so a job the runner picks up in
# the moment between them is cancelled. That window is a fraction of a second.
# The window it replaces was the whole upgrade, roughly three minutes of
# service restarts. "unattended-upgrades" stays installed but inert, so
# `apt-config` shows the override in effect.
cat > /etc/apt/apt.conf.d/52homefield-no-unattended-upgrade <<'EOF'
// homefield#8: upgrades run from homefield-maintenance.timer, only while idle.
APT::Periodic::Unattended-Upgrade "0";
EOF

install -m 755 "$script_dir/guest/homefield-maintenance" /usr/local/sbin/homefield-maintenance

cat > /etc/systemd/system/homefield-maintenance.service <<'EOF'
[Unit]
Description=Install OS updates while the CI runner is idle
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/homefield-maintenance
EOF

# 07:00 guest time (Lima copies the Mac's time zone): in the deployment this
# came from, none of ~800 PR runs started between 07:00 and 08:00. Change it
# with a drop-in (`systemctl edit homefield-maintenance.timer`: an empty
# `OnCalendar=` first, or the new time adds to this one), which
# re-provisioning leaves alone. The timer is not Persistent: a missed run would
# fire at boot, just as the runner comes online and may pick up a queued job.
cat > /etc/systemd/system/homefield-maintenance.timer <<'EOF'
[Unit]
Description=Daily idle-time OS updates for the CI runner

[Timer]
OnCalendar=*-*-* 07:00

[Install]
WantedBy=timers.target
EOF

# ── Memory sampler ──────────────────────────────────────────────────────────
# One line per minute in /var/log/homefield/memwatch-<date>.csv, taken from
# samples every 2 seconds. sysstat's 10-minute samples miss the short spikes
# (a build, a test run) that decide how small the VM's memory can be set, so
# this keeps the per-minute *peak*. "Used" is MemTotal - MemAvailable: what
# cannot be reclaimed, and so what an out-of-memory kill is about. `job` is 1
# if a job ran at any time in the minute; `oom_kills` is the kernel's
# cumulative counter (it restarts at 0 after a reboot); `boot` is the epoch of
# that boot (btime in /proc/stat, 0 when unreadable), which says when the
# counter began and lets `bin/homefield memory` tell a first row that holds
# only in-window kills from one that also holds earlier ones (#91). Files
# older than 90 days are deleted. Read it with `bin/homefield memory`.
install -m 755 "$script_dir/guest/homefield-memwatch" /usr/local/sbin/homefield-memwatch

cat > /etc/systemd/system/homefield-memwatch.service <<'EOF'
[Unit]
Description=Per-minute peak memory log for the CI runner

[Service]
ExecStart=/usr/local/sbin/homefield-memwatch
Restart=always
RestartSec=5
Nice=10

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now homefield-cleanup.timer homefield-maintenance.timer
# restart, not just enable: a re-run may have changed the script, and the
# running copy would keep the old one. Nothing depends on it, so it never
# blocks a job; the minute in progress is lost.
systemctl enable homefield-memwatch.service
systemctl restart homefield-memwatch.service

# Bounded warm-up check: confirm Docker responds, the runner service is active,
# and both maintenance timers are enabled and active before the first job.
# A prepare-only run has no runner service yet: docker and timers only.
warm_guest() {
  local missing=() t
  if ! timeout 10 docker info >/dev/null 2>&1; then
    missing+=(docker)
  fi
  if [ "${prepare:-0}" != 1 ]; then
    if [ -z "${svc_unit:-}" ] || ! systemctl is-active --quiet "$svc_unit"; then
      missing+=(runner)
    fi
  fi
  for t in homefield-cleanup.timer homefield-maintenance.timer; do
    if ! systemctl is-enabled --quiet "$t" || ! systemctl is-active --quiet "$t"; then
      missing+=(timers)
      break
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    if [ "${prepare:-0}" = 1 ]; then
      echo "provision.sh: warm-up complete (docker, timers)"
    else
      echo "provision.sh: warm-up complete (docker, runner, timers)"
    fi
  else
    echo "provision.sh: warm-up incomplete (${missing[*]})" >&2
  fi
}
warm_guest

# Reports the registration as it is, which differs from the settings when an
# existing registration was kept. Labels are not in the runner's config; the
# runners page shows them.
# The runner is set up by now, so a config it cannot read fails nothing.
if [ "${prepare:-0}" = 1 ]; then
  echo "provision.sh: prepared ${RUNNER_VERSION} (no registration; a clone of this VM registers on its first re-register)"
elif { read -r reg_name && read -r reg_url; } < <(runner_setting agentName gitHubUrl) && [ -n "$reg_name" ] && [ -n "$reg_url" ]; then
  echo "provision.sh: runner ${reg_name} (${RUNNER_VERSION}) registered at ${reg_url}"
else
  echo "provision.sh: runner provisioned (${RUNNER_VERSION}); could not read its name and URL from ${RUNNER_HOME}/.runner" >&2
fi
