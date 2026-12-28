#!/usr/bin/env bash
# The diagnose command: collection and the two renderings.
#
# ── diagnose ────────────────────────────────────────────────────────────────
# One read-only report over state the other commands already look at, for the
# moment an install, upgrade or adopt has gone wrong: the VM (status's checks,
# plus isolation), the runner group on GitHub's side, and preflight's
# prerequisites. It collects everything into DG_* first and prints afterwards,
# so the human and the --json form say the same thing, and --json prints
# nothing but the JSON on stdout.
#
# Read-only is a property to keep: nothing here starts or stops the VM or the
# runner, registers, or writes. `limactl shell` starts a stopped instance, so
# the guest is only asked about a VM that lists as Running. Unlike the
# loopback probe of install, nothing opens a listener on the Mac.
#
# Every gh call is bounded by runner_on_github's GH_TIMEOUT, which comes first
# and decides whether the later ones are made at all: the runner group and its
# repositories are only read once GitHub has answered it.

# dg_warn <text>: something that could not be checked; not a problem found.
dg_warn() { DG_WARN+=("$1"); }
# dg_hint <text>: a next step, for a runner that is otherwise healthy.
dg_hint() { DG_HINT+=("$1"); }

# What diagnose found. A state is a short word; "skipped" says the question was
# not asked, and DG_SKIP_WHY why (the first reason the guest checks stopped).
DG_CREATED="" DG_VM_STATUS="" DG_GUEST="" DG_SKIP_WHY=""
DG_ISO="" DG_ISO_WHY="" DG_LB="skipped" DG_LB_DETAIL=""
DG_REG="" DG_NAME="" DG_URL="" DG_ID=""
DG_GH="" DG_GH_WHY="" DG_GH_STATUS="" DG_GH_BUSY=""
DG_SVC="" DG_UNIT="" DG_VER="" DG_PKGS_STATE="" DG_PKGS="" DG_NPM="" DG_DNS="" DG_DNS_SERVERS=""
DG_SCOPE="" DG_GROUP="" DG_GROUP_WHY="" DG_GROUP_NAME="" DG_GROUP_ID=""
DG_GROUP_VIS="" DG_GROUP_PUB="" DG_REPOS=""
DG_EPH="" DG_RESET_VM="" DG_RESET_ERR="" DG_EPH_ERR="" DG_BEHIND=0
DG_SCALER="off" DG_SCALER_AT="" DG_SCALER_RESULT="" DG_SCALER_ACTION=""
DG_WEBHOOK="" DG_WEBHOOK_AGENT="" DG_WEBHOOK_CONFIG="" DG_WEBHOOK_SECRET="" DG_WEBHOOK_RECEIVER="" DG_WEBHOOK_PORT="" DG_WEBHOOK_URL=""
DG_P_CHECK=() DG_P_MSG=() DG_P_FIX=() DG_WARN=() DG_HINT=()

dg_reset() {
  DG_CREATED="unknown" DG_VM_STATUS="" DG_GUEST="skipped" DG_SKIP_WHY=""
  DG_ISO="skipped" DG_ISO_WHY="" DG_LB="skipped" DG_LB_DETAIL=""
  DG_REG="skipped" DG_NAME="" DG_URL="" DG_ID=""
  DG_GH="skipped" DG_GH_WHY="" DG_GH_STATUS="" DG_GH_BUSY=""
  DG_SVC="skipped" DG_UNIT="" DG_VER="" DG_PKGS_STATE="skipped" DG_PKGS="" DG_NPM="skipped" DG_DNS="skipped" DG_DNS_SERVERS=""
  DG_SCOPE="" DG_GROUP="skipped" DG_GROUP_WHY="" DG_GROUP_NAME="" DG_GROUP_ID=""
  DG_GROUP_VIS="" DG_GROUP_PUB="" DG_REPOS=""
  DG_EPH="" DG_RESET_VM="" DG_RESET_ERR="" DG_EPH_ERR="" DG_BEHIND=0
  DG_SCALER="off" DG_SCALER_AT="" DG_SCALER_RESULT="" DG_SCALER_ACTION=""
  DG_WEBHOOK="" DG_WEBHOOK_AGENT="" DG_WEBHOOK_CONFIG="" DG_WEBHOOK_SECRET="" DG_WEBHOOK_RECEIVER="" DG_WEBHOOK_PORT="" DG_WEBHOOK_URL=""
  DG_P_CHECK=() DG_P_MSG=() DG_P_FIX=() DG_WARN=() DG_HINT=()
}

# dg_problem <check> <what is wrong> <what fixes it>: makes the run exit 1.
dg_problem() {
  DG_P_CHECK+=("$1")
  DG_P_MSG+=("$2")
  DG_P_FIX+=("$3")
}

# dg_collect_guest: the checks that ask the VM, for one that is Running. They
# stop at the first answer that makes the rest meaningless (the guest cannot be
# asked, no runner is registered), saying so in DG_SKIP_WHY.
dg_collect_guest() {
  local rc=0 on=0 raw words=() i
  DG_GUEST="checked"
  isolation_probe || rc=$?
  case "$rc" in
    0) DG_ISO="verified" ;;
    1)
      DG_ISO="failed"
      DG_ISO_WHY="$ISOLATION_WHY"
      dg_problem isolation "$ISOLATION_WHY" "recreate the VM without host mounts: bin/homefield uninstall --instance ${INSTANCE}, then install again (docs/runbook.md, \"Setup\")"
      ;;
    *)
      DG_ISO="unknown"
      DG_ISO_WHY="$ISOLATION_WHY"
      DG_SKIP_WHY="the VM could not be asked"
      dg_problem isolation "$ISOLATION_WHY" "limactl shell ${INSTANCE} true shows why the VM does not answer"
      return 0
      ;;
  esac
  loopback_recorded_state
  DG_LB="$LB_RECORDED_STATE"
  DG_LB_DETAIL="$LB_RECORDED_DETAIL"
  case "$DG_LB" in
    open)
      dg_problem loopback "VM ${INSTANCE} reaches the Mac's loopback (docs/runbook.md, \"Host loopback exposure\")" "recreate the VM or run bin/homefield upgrade --instance ${INSTANCE}"
      ;;
    not-verified)
      dg_warn "host loopback boundary not verified for VM ${INSTANCE}; assume it can reach the Mac's loopback (run 'bin/homefield upgrade --instance ${INSTANCE}')"
      ;;
    stale)
      dg_warn "host loopback probe for VM ${INSTANCE} is stale (${DG_LB_DETAIL})"
      ;;
    skipped)
      dg_warn "host loopback probe was skipped for VM ${INSTANCE}; assume it can reach the Mac's loopback (run 'bin/homefield upgrade --instance ${INSTANCE}')"
      ;;
    verified|unknown|*)
      ;;
  esac
  rc=0
  registered || rc=$?
  case "$rc" in
    0) DG_REG="yes" ;;
    1)
      DG_REG="no"
      DG_SKIP_WHY="no runner is registered"
      dg_problem registration "no runner is registered in VM ${INSTANCE}" "bin/homefield install --instance ${INSTANCE} --url https://github.com/<org>[/<repo>]"
      return 0
      ;;
    *)
      DG_REG="unknown"
      DG_SKIP_WHY="the VM could not be asked"
      dg_problem registration "could not ask VM ${INSTANCE} whether its runner is registered" "limactl shell ${INSTANCE} true shows why the VM does not answer"
      return 0
      ;;
  esac
  load_runner_settings
  DG_NAME="$RS_NAME" DG_URL="$RS_URL" DG_ID="$RS_ID"
  if [ -z "$DG_NAME" ] || [ -z "$DG_URL" ]; then
    DG_GH_WHY="the runner's settings could not be read"
    dg_problem registration "the runner is registered, but its settings (${RUNNER_HOME}/.runner) could not be read" "see docs/runbook.md, \"Failure modes\""
  else
    runner_on_github "$DG_URL" "$DG_ID" || on=$?
    case "$on" in
      0)
        DG_GH="listed"
        DG_GH_STATUS="$RUNNER_GH_STATUS"
        DG_GH_BUSY="$RUNNER_GH_BUSY"
        if [ "$DG_GH_STATUS" = offline ]; then
          dg_problem github "GitHub lists the runner ${DG_NAME} as offline" "see docs/runbook.md, \"Failure modes\" (the service below, and the VM's network)"
        fi
        ;;
      1)
        DG_GH="not-listed"
        dg_problem github "GitHub does not list the runner ${DG_NAME}: it removes runners that have not connected for more than 14 days" "$(removed_recovery "$DG_URL" "$DG_NAME")"
        ;;
      3)
        DG_GH="timed-out"
        DG_GH_WHY="timed out after ${GH_TIMEOUT}s; the network may be down"
        dg_warn "GitHub was not asked: ${DG_GH_WHY}"
        ;;
      *)
        DG_GH="not-checked"
        if [ -n "$DG_ID" ]; then
          DG_GH_WHY="needs gh with admin access to ${DG_URL}"
        else
          DG_GH_WHY="no runner id in the VM's settings"
        fi
        dg_warn "GitHub was not asked: ${DG_GH_WHY}"
        ;;
    esac
  fi
  if runner_service_state; then
    DG_SVC="running"
    DG_UNIT="$SERVICE_UNIT"
  else
    DG_SVC="stopped"
    DG_UNIT="$SERVICE_UNIT"
    if [ -n "$SERVICE_UNIT" ]; then
      dg_problem service "the runner's service ${SERVICE_UNIT} is not running" "limactl shell ${INSTANCE} sudo systemctl start ${SERVICE_UNIT}"
    else
      dg_problem service "the runner has no service installed" "bin/homefield install --instance ${INSTANCE} (on a registered runner this re-provisions it)"
    fi
  fi
  DG_VER="$(runner_version)"
  # The probe's failure is absorbed, the way status's is: a transient guest
  # error is a report with no package list, not an aborted diagnose.
  raw=""
  raw="$(runner_extra_packages)" || raw=""
  read -ra words <<<"$raw"
  for ((i = 0; i < ${#words[@]}; i++)); do
    DG_PKGS="${DG_PKGS:+$DG_PKGS }${words[i]}"
  done
  DG_PKGS_STATE="listed"
  rc=0
  npm_state || rc=$?
  case "$rc" in
    0) DG_NPM="ok" ;;
    1)
      DG_NPM="broken"
      dg_problem npm "the runner's bundled npm is broken: JS actions fail at \"Set up runner\"" "bin/homefield upgrade --instance ${INSTANCE} (docs/runbook.md, \"Runner updates\")"
      ;;
    *)
      DG_NPM="unknown"
      dg_problem npm "could not ask VM ${INSTANCE} whether the runner's npm works" "limactl shell ${INSTANCE} true shows why the VM does not answer"
      ;;
  esac
  dg_collect_dns
}

# dg_collect_dns: whether the VM's resolver answers public names (#345). Notes,
# never problems: the fault is in the network's resolver, so an update did not
# cause it and rolling one back cannot fix it (the #361 rule below).
dg_collect_dns() {
  local host using="the Mac's resolver"
  host="$(github_host "$DG_URL")"
  DG_DNS="$(dns_state "$host")"
  DG_DNS_SERVERS="$(runner_dns 2>/dev/null)" || DG_DNS_SERVERS=""
  [ -z "$DG_DNS_SERVERS" ] || using="$DG_DNS_SERVERS"
  case "$DG_DNS" in
    filtered)
      dg_warn "DNS in VM ${INSTANCE} answers ${host} but not example.com, so ${using} filters public names and jobs that need one fail; bin/homefield upgrade --instance ${INSTANCE} --dns \"<ip> <ip>\" uses other servers (docs/runbook.md, \"DNS in the VM\")"
      ;;
    no-github)
      dg_warn "DNS in VM ${INSTANCE} answers example.com but not ${host}, so the runner cannot reach GitHub (asked through ${using}); bin/homefield upgrade --instance ${INSTANCE} --dns \"<ip> <ip>\" uses other servers, and --dns \"\" the Mac's resolver (docs/runbook.md, \"DNS in the VM\")"
      ;;
    down)
      dg_warn "DNS in VM ${INSTANCE} answers neither ${host} nor example.com (asked through ${using}); the network may be down (docs/runbook.md, \"DNS in the VM\")"
      ;;
    unknown) dg_warn "DNS in VM ${INSTANCE} could not be checked" ;;
  esac
}

# dg_collect_watcher: the sleep/wake watcher's facts for this VM — only
# interesting when the automatic fallback is on (the watcher acts on this
# VM's routing then). Mac-level facts, so this is file reads, no guest and
# no GitHub: a missing agent is a hint (a capability gap, not a health
# problem: the fallback still covers stop and start, the update did not
# cause the gap, and rolling an update back cannot fix it — a problem here
# made every auto-update roll back forever, #361), a failed last run is a
# hint too (it self-heals on the next start or wake, but until then the
# repositories stay hosted).
DG_WATCHER="" DG_WATCHER_RUN_AT="" DG_WATCHER_MODE="" DG_WATCHER_RESULT=""
dg_collect_watcher() {
  DG_WATCHER="off"; DG_WATCHER_RUN_AT=""; DG_WATCHER_MODE=""; DG_WATCHER_RESULT=""
  [ "$(state_get auto_route)" = "1" ] || return 0
  route_watcher_last_run
  DG_WATCHER_RUN_AT="$RW_LAST_RUN_AT" DG_WATCHER_MODE="$RW_LAST_MODE" DG_WATCHER_RESULT="$RW_LAST_RESULT"
  if [ ! -f "$(route_watcher_plist_path)" ]; then
    DG_WATCHER="not-installed"
    dg_hint "the route watcher is not installed; the automatic fallback covers stop and start but not sleep and wake — bin/homefield upgrade --auto-route installs it"
    return 0
  fi
  DG_WATCHER="installed"
  if [ -z "$RW_LAST_RUN" ]; then
    DG_WATCHER="no-run"
  elif [ "$RW_LAST_RESULT" = "failed" ]; then
    DG_WATCHER="failed"
    dg_hint "the route watcher's last run (${RW_LAST_MODE} at ${RW_LAST_RUN_AT}) did not finish; the repositories it did not reach keep their routing until the next start or wake — see $(route_watcher_log_file)"
  fi
  # The pending restores (#342): entries still in autoflip are routed
  # repositories on hosted runners. Only a VM that is up turns that into a
  # problem — a stopped VM's entries are the documented wait for the next
  # start — and only when the runner's URL is known, because the entries are
  # matched against its registration scope.
  if [ "$DG_VM_STATUS" = "Running" ] && [ -n "$DG_URL" ] && pending_restore_count "$DG_URL"; then
    if [ "$PENDING_RESTORE" -gt 0 ]; then
      local w="repositories" verb="are"
      if [ "$PENDING_RESTORE" = 1 ]; then w="repository"; verb="is"; fi
      dg_problem pending-restore \
        "${PENDING_RESTORE} ${w} ${verb} still on hosted runners while VM ${INSTANCE} is up: a wake or start's restore did not land" \
        "bin/homefield start --instance ${INSTANCE} (or the demand scaler's next tick) retries the restore"
    fi
  fi
  return 0
}

# dg_collect_sleep: a hint when this Mac goes to sleep on its own and nothing
# keeps it awake during a job (#371): the sleep/wake agent does, when it is
# installed and not told otherwise. `pmset -g custom` lists every power source's
# settings, and `sleep 0` is never.
dg_collect_sleep() {
  local plist settings why
  command -v pmset >/dev/null 2>&1 || return 0
  settings="$(pmset -g custom 2>/dev/null)" || return 0
  printf '%s\n' "$settings" | awk '$1 == "sleep" && $2 > 0 { found = 1 } END { exit !found }' || return 0
  plist="$(route_watcher_plist_path)"
  if [ ! -f "$plist" ]; then
    why="bin/homefield upgrade --auto-route installs the agent that keeps it awake"
  elif [ "$(plist_env "$plist" HOMEFIELD_WATCH_KEEP_AWAKE 2>/dev/null)" = 0 ]; then
    why="HOMEFIELD_WATCH_KEEP_AWAKE=0 turned that off"
  else
    return 0
  fi
  dg_hint "this Mac sleeps when idle, and a job running then is lost: ${why} (docs/runbook.md, \"Staying awake during a job\")"
}

# dg_collect_state: the instance's own state file — the ephemeral mode and
# its error records — Mac-level reads, like the watcher's, so they are
# asked even when the VM is not. An error record is a problem: the runner
# is not re-registering, or the reset is not running, and re-register is
# the fix for both.
dg_collect_state() {
  DG_EPH="" DG_RESET_VM="" DG_RESET_ERR="" DG_EPH_ERR=""
  [ "$(state_get ephemeral)" = "1" ] || return 0
  DG_EPH=1
  DG_RESET_VM="$(state_get reset_vm)"
  DG_RESET_ERR="$(state_get reset_error)"
  DG_EPH_ERR="$(state_get ephemeral_error)"
  if [ -n "$DG_RESET_ERR" ]; then
    dg_problem vm-reset \
      "the VM reset failed (${DG_RESET_ERR}); the runner still re-registers, but every registration clones the stale VM" \
      "bin/homefield re-register --instance ${INSTANCE} retries the reset"
  fi
  if [ -n "$DG_EPH_ERR" ]; then
    dg_problem ephemeral \
      "the ephemeral registration is in ERROR (${DG_EPH_ERR}); the runner takes no jobs until it re-registers" \
      "bin/homefield re-register --instance ${INSTANCE}"
  fi
  return 0
}

# dg_collect_scaler: the demand scaler's last tick, from the record the
# route-watcher agent's helper writes (fleet watch's own state). Only
# interesting when the agent is installed — the same agent drives the
# ticks — and a failed tick is a hint, not a problem: it scales nothing
# and says so, and the next interval's tick answers the demand it left
# queued.
dg_collect_scaler() {
  DG_SCALER="off" DG_SCALER_AT="" DG_SCALER_RESULT="" DG_SCALER_ACTION=""
  [ -f "$(route_watcher_plist_path)" ] || return 0
  local f key value
  f="$(scale_state_file)"
  if [ -f "$f" ]; then
    while IFS='=' read -r key value || [ -n "$key" ]; do
      case "$key" in
        last_tick_at) DG_SCALER_AT="$value" ;;
        last_result) DG_SCALER_RESULT="$value" ;;
        last_action) DG_SCALER_ACTION="$value" ;;
      esac
    done <"$f"
  fi
  if [ -z "$DG_SCALER_AT" ]; then
    DG_SCALER="no-run"
  elif [ "$DG_SCALER_RESULT" = "failed" ]; then
    DG_SCALER="failed"
    dg_hint "the demand scaler's last tick (${DG_SCALER_AT}) did not finish; the demand it did not serve waits for the next tick — see $(route_watcher_log_file)"
  else
    DG_SCALER="ok"
  fi
  return 0
}

# dg_collect_webhook: the webhook receiver's pieces, the ones `webhook
# status` reports, from the same read-only checks: whether the agent is
# loaded, whether the setup's config and secret are there, and whether the
# receiver answers its healthz on the loopback port. Only interesting when
# the agent is installed — a Mac without the receiver shows nothing. Each
# degraded piece is a problem: a receiver that is not serving deliveries
# leaves a dark VM's wake waiting for the tick interval.
dg_collect_webhook() {
  DG_WEBHOOK="" DG_WEBHOOK_AGENT="" DG_WEBHOOK_CONFIG="" DG_WEBHOOK_SECRET="" DG_WEBHOOK_RECEIVER="" DG_WEBHOOK_PORT="" DG_WEBHOOK_URL=""
  [ -f "$(webhook_plist_path)" ] || return 0
  DG_WEBHOOK=1
  local list hostname="" port=""
  list="$(launchctl list 2>/dev/null || true)"
  case "$list" in
    *"com.homefield.webhook"*) DG_WEBHOOK_AGENT="loaded" ;;
    *) DG_WEBHOOK_AGENT="not-loaded" ;;
  esac
  if [ "$DG_WEBHOOK_AGENT" = "not-loaded" ]; then
    dg_problem webhook \
      "the webhook receiver's agent is installed but not loaded; deliveries are not served" \
      "launchctl load $(webhook_plist_path)"
  fi
  hostname="$(webhook_config_get hostname || true)"
  port="$(webhook_config_get port || true)"
  if [ -z "$hostname" ] || [ -z "$port" ]; then
    DG_WEBHOOK_CONFIG="missing"
    dg_problem webhook \
      "the webhook receiver's setup is incomplete (its config does not name a hostname and a port)" \
      "re-run 'homefield webhook setup --hostname <fqdn>'"
    return 0
  fi
  DG_WEBHOOK_CONFIG="ok"
  DG_WEBHOOK_PORT="$port"
  DG_WEBHOOK_URL="https://${hostname}/webhook"
  # The secret too: the receiver answers its healthz without it, but every
  # delivery is refused (503) — webhook status checks it for the same
  # reason. Presence only; the value is never read here.
  if [ -s "$(webhook_secret_file)" ]; then
    DG_WEBHOOK_SECRET="present"
  else
    DG_WEBHOOK_SECRET="missing"
    dg_problem webhook \
      "the webhook receiver's secret is missing or empty; every delivery is refused" \
      "re-run 'homefield webhook setup'"
  fi
  if webhook_receiver_answers "$port"; then
    DG_WEBHOOK_RECEIVER="listening"
  elif webhook_port_free "$port"; then
    DG_WEBHOOK_RECEIVER="not-answering"
    dg_problem webhook \
      "the webhook receiver is not answering on 127.0.0.1:${port}" \
      "check $(webhook_log_file); re-run 'homefield webhook setup' if it does not come back"
  else
    DG_WEBHOOK_RECEIVER="port-held"
    dg_problem webhook \
      "127.0.0.1:${port} is held by another process, not the webhook receiver" \
      "re-run 'homefield webhook setup' with another --port"
  fi
  return 0
}

# dg_collect_vm: whether the VM is there, and for a Running one the guest
# checks. Anything else is reported and the guest is left alone.
dg_collect_vm() {
  if ! command -v limactl >/dev/null 2>&1; then
    # The prerequisites already carry this as a problem.
    DG_SKIP_WHY="Lima is not installed"
    return 0
  fi
  if ! DG_VM_STATUS="$(vm_status)"; then
    DG_VM_STATUS=""
    DG_SKIP_WHY="Lima could not be asked"
    dg_problem vm "could not ask Lima about VM ${INSTANCE} (limactl list failed, or lists it without a status)" "limactl list"
    return 0
  fi
  if [ -z "$DG_VM_STATUS" ]; then
    DG_CREATED="no"
    DG_SKIP_WHY="the VM does not exist"
    dg_problem vm "VM ${INSTANCE} is not created" "bin/homefield install --instance ${INSTANCE} --url https://github.com/<org>[/<repo>]"
    return 0
  fi
  DG_CREATED="yes"
  if vm_version_behind; then DG_BEHIND=1; fi
  if [ "$DG_VM_STATUS" != "Running" ]; then
    DG_SKIP_WHY="the VM is ${DG_VM_STATUS}, and diagnose never starts it"
    dg_problem vm "VM ${INSTANCE} is ${DG_VM_STATUS}, not Running: the runner takes no jobs" "bin/homefield start --instance ${INSTANCE}"
    [ "$DG_VM_STATUS" != "Stopped" ] || dg_collect_dark
    return 0
  fi
  dg_collect_guest
}

# dg_collect_version: the note for a VM behind this tool (#379). Not a problem:
# update runs diagnose to decide on a rollback (#361). An unregistered VM is not
# told to upgrade, which refuses it.
dg_collect_version() {
  [ "$DG_BEHIND" = 1 ] && [ "$DG_REG" != no ] || return 0
  dg_warn "VM ${INSTANCE}: $(vm_version_note)"
}

# dg_collect_dark: whether GitHub still lists the runner of a VM the demand
# scaler stopped, from the scaler's record, since a stopped VM cannot be asked
# (#368). DG_URL stays empty, so the group is not looked up.
dg_collect_dark() {
  local on=0
  scale_dark_lookup "$INSTANCE" || return 0
  runner_on_github "$DARK_HIT_URL" "$DARK_HIT_ID" || on=$?
  case "$on" in
    0)
      DG_GH="listed"
      DG_GH_STATUS="$RUNNER_GH_STATUS"
      DG_GH_BUSY="$RUNNER_GH_BUSY"
      if [ -n "$DARK_HIT_DAYS" ] && [ "$DARK_HIT_DAYS" -gt "$SCALE_KEEPALIVE_DAYS" ]; then
        dg_warn "the scaler stopped VM ${INSTANCE}, its runner was last known online ${DARK_HIT_DAYS} days ago, and GitHub removes one that has not connected for more than 14 days: start it"
      fi
      ;;
    1)
      DG_GH="not-listed"
      dg_problem github "GitHub does not list the runner of ${INSTANCE}: it removes runners that have not connected for more than 14 days" "$(removed_recovery "$DARK_HIT_URL" "")"
      ;;
    3)
      DG_GH="timed-out"
      DG_GH_WHY="timed out after ${GH_TIMEOUT}s; the network may be down"
      dg_warn "GitHub was not asked: ${DG_GH_WHY}"
      ;;
    *)
      DG_GH="not-checked"
      DG_GH_WHY="needs gh with admin access to ${DARK_HIT_URL}"
      dg_warn "GitHub was not asked: ${DG_GH_WHY}"
      ;;
  esac
}

# dg_collect_group: the runner group the runner is in, from GitHub. Only an
# organization's runner has one; a repository's (and so a personal account's)
# registration has none, which is not an error.
dg_collect_group() {
  local scope org row name vis pub gid rc wide="" repos host
  if [ -z "$DG_URL" ]; then
    DG_GROUP_WHY="$DG_SKIP_WHY"
    [ -n "$DG_GROUP_WHY" ] || DG_GROUP_WHY="the runner's registration was not read"
    return 0
  fi
  if ! scope="$(api_scope "$DG_URL" 2>/dev/null)"; then
    DG_GROUP_WHY="the runner's URL (${DG_URL}) is not an organization or repository"
    return 0
  fi
  host="$(github_host "$DG_URL")"
  case "$scope" in
    repos/*)
      DG_SCOPE="repository"
      DG_GROUP="n/a"
      return 0
      ;;
  esac
  DG_SCOPE="organization"
  org="${scope#orgs/}"
  if [ "$DG_GH" != "listed" ]; then
    DG_GROUP_WHY="GitHub did not list the runner, so its group is unknown"
    return 0
  fi
  # Reached only after GitHub answered the runner list in time (see above).
  # The runner list names no group, so find_runner_group asks each group which
  # runners it holds.
  rc=0
  row="$(find_runner_group "$org" "$DG_ID" "$host")" || rc=$?
  if [ "$rc" = 3 ]; then
    DG_GROUP="not-checked"
    DG_GROUP_WHY="gh could not list the runner groups of ${org} (needs an organization owner with the admin:org scope)"
    dg_warn "runner group not checked: ${DG_GROUP_WHY}; gh auth refresh -h ${host} -s admin:org"
    return 0
  fi
  if [ "$rc" != 0 ]; then
    DG_GROUP="not-checked"
    if [ "$rc" = 2 ]; then
      DG_GROUP_WHY="gh could not list the runners of every runner group in ${org}, and the runner is in none of the others"
    else
      DG_GROUP_WHY="the runner (id ${DG_ID}) is in none of the runner groups gh listed for ${org}"
    fi
    dg_warn "runner group not checked: ${DG_GROUP_WHY}"
    return 0
  fi
  IFS=$'\t' read -r name vis pub gid <<<"$row"
  DG_GROUP="checked"
  DG_GROUP_NAME="$name" DG_GROUP_ID="$gid" DG_GROUP_VIS="$vis" DG_GROUP_PUB="$pub"
  # The same test as ensure_group's. The Default group is open to the whole
  # organization on purpose on a plan without custom groups (docs/runbook.md,
  # "Plans"), so that alone is a note; public repositories are never fine.
  wide="$(group_wide "$org" "$vis" "$pub")"
  if [ -n "$wide" ]; then
    if [ "$(lower "$name")" = default ] && [ "$pub" != true ]; then
      dg_warn "runner group ${name}: ${wide}; right only if you trust every repository in ${org} (docs/runbook.md, \"Runner group\")"
    else
      dg_problem group "runner group ${name} is wider than it should be: ${wide}" "narrow it to selected repositories with public ones off in ${org}'s Actions settings, Runner groups (docs/runbook.md, \"Runner group\")"
    fi
  fi
  if [ "$vis" = selected ]; then
    if repos="$(group_repositories "$org" "$gid" "$host")"; then
      DG_REPOS="$repos"
      if [ -z "$repos" ]; then
        dg_hint "no repository is in runner group ${name} yet: bin/homefield adopt --repo <owner>/<repo>"
      fi
    else
      DG_GROUP="not-checked"
      DG_GROUP_WHY="gh could not list the repositories of runner group ${name}"
      dg_warn "runner group ${name}: ${DG_GROUP_WHY}"
    fi
  fi
}

# dg_collect_prerequisites: preflight's checks, from the same code. A failed
# check is a problem (its message names the fix); a warning is shown with the
# checks and is not a problem, as in preflight.
dg_collect_prerequisites() {
  local i
  # In a run over several VMs the prerequisites are collected and printed once,
  # by the parent: they do not differ per instance (#182).
  [ "${HOMEFIELD_DIAGNOSE_SKIP_PREREQS:-}" != 1 ] || return 0
  preflight_collect
  for ((i = 0; i < ${#PF_NAME[@]}; i++)); do
    [ "${PF_LEVEL[i]}" != fail ] || dg_problem "prerequisite:${PF_NAME[i]}" "${PF_MSG[i]}" ""
  done
}

# dg_render_prereqs: the Prerequisites section, between two blank lines as in
# the single-VM report; a multi-VM run prints it once before its VM blocks.
dg_render_prereqs() {
  local i n=${#PF_NAME[@]}
  hf_print ""
  hf_print "Prerequisites:"
  for ((i = 0; i < n; i++)); do
    pf_render_row "- " "$i"
  done
  hf_print ""
}

# dg_json_prereqs: the prerequisites array alone, for both JSON forms.
dg_json_prereqs() {
  local i n=${#PF_NAME[@]} first=1
  printf '['
  for ((i = 0; i < n; i++)); do
    [ "$first" = 1 ] || printf ','
    first=0
    printf '\n    {"name": %s, "status": %s, "message": %s}' "$(json_str "${PF_NAME[i]}")" "$(json_str "${PF_LEVEL[i]}")" "$(json_str "${PF_MSG[i]}")"
  done
  printf '\n  ]'
}

# dg_gh_text: the "On GitHub" line.
dg_gh_text() {
  case "$DG_GH" in
    listed)
      if [ -n "$DG_GH_STATUS" ]; then
        local busy=""
        if [ "$DG_GH_BUSY" = true ]; then busy=", busy"; elif [ "$DG_GH_BUSY" = false ]; then busy=", idle"; fi
        echo "listed (${DG_GH_STATUS}${busy})"
      else
        echo "listed"
      fi
      ;;
    not-listed) echo "NOT listed (GitHub removes runners that have not connected for more than 14 days)" ;;
    timed-out | not-checked) echo "not checked (${DG_GH_WHY})" ;;
    *) echo "skipped (${DG_SKIP_WHY:-${DG_GH_WHY}})" ;;
  esac
}

dg_render_human() {
  local i n why repo list
  why="${DG_SKIP_WHY:-nothing to ask}"
  hf_print "VM ${INSTANCE}:"
  case "$DG_CREATED" in
    yes) hf_print "  - Created: yes (${DG_VM_STATUS})" ;;
    no) hf_print "  - Created: no" ;;
    *) hf_print "  - Created: unknown" ;;
  esac
  if [ "$DG_GUEST" != "checked" ]; then
    hf_print "  - Guest checks: skipped (${why})"
    [ "$DG_GH" = skipped ] || hf_print "  - On GitHub: $(dg_gh_text)"
  else
    case "$DG_ISO" in
      verified) hf_print "  - Isolation: verified (no host data mounts, /Users hidden)" ;;
      failed) hf_print "  - Isolation: $(color_wrap 3 "BROKEN") (${DG_ISO_WHY})" ;;
      *) hf_print "  - Isolation: unknown (${DG_ISO_WHY})" ;;
    esac
    case "$DG_LB" in
      verified) hf_print "  - Loopback: verified (closed)" ;;
      open) hf_print "  - Loopback: $(color_wrap 3 "OPEN") (${DG_LB_DETAIL})" ;;
      not-verified) hf_print "  - Loopback: $(color_wrap 2 "not verified") (${DG_LB_DETAIL})" ;;
      stale) hf_print "  - Loopback: $(color_wrap 2 "stale") (${DG_LB_DETAIL})" ;;
      skipped) hf_print "  - Loopback: $(color_wrap 2 "skipped") (${DG_LB_DETAIL})" ;;
      unknown|*) hf_print "  - Loopback: not checked (pre-dates probe recording)" ;;
    esac
    case "$DG_REG" in
      yes)
        if [ -n "$DG_NAME" ] && [ -n "$DG_URL" ]; then
          hf_print "  - Registered: yes (${DG_NAME}${DG_ID:+, id ${DG_ID}}, at ${DG_URL})"
        else
          hf_print "  - Registered: yes (its details could not be read)"
        fi
        ;;
      no) hf_print "  - Registered: no" ;;
      unknown) hf_print "  - Registered: unknown (could not ask the VM)" ;;
      *) hf_print "  - Registered: skipped (${why})" ;;
    esac
    if [ "$DG_REG" = yes ]; then
      hf_print "  - On GitHub: $(dg_gh_text)"
      case "$DG_SVC" in
        running) hf_print "  - Service: running (${DG_UNIT})" ;;
        *) hf_print "  - Service: $(color_wrap 3 "NOT running") (${DG_UNIT:-no service installed})" ;;
      esac
      hf_print "  - Version: ${DG_VER}"
      hf_print "  - Extra packages: ${DG_PKGS:-none}"
      case "$DG_NPM" in
        ok) hf_print "  - npm: $(color_wrap 1 ok)" ;;
        broken) hf_print "  - npm: $(color_wrap 3 "BROKEN") (a runner self-update can flatten the externals symlinks; docs/runbook.md, \"Runner updates\")" ;;
        *) hf_print "  - npm: unknown (could not ask the VM)" ;;
      esac
      local using="the Mac's resolver"
      [ -z "$DG_DNS_SERVERS" ] || using="$DG_DNS_SERVERS"
      case "$DG_DNS" in
        ok) hf_print "  - DNS: $(color_wrap 1 ok) (${using})" ;;
        filtered | no-github | down) hf_print "  - DNS: $(color_wrap 2 "$DG_DNS") (${using})" ;;
        *) hf_print "  - DNS: unknown (could not be checked)" ;;
      esac
    else
      hf_print "  - On GitHub: skipped (${why})"
      hf_print "  - Service: skipped (${why})"
      hf_print "  - Version: skipped (${why})"
      hf_print "  - Extra packages: skipped (${why})"
      hf_print "  - npm: skipped (${why})"
      hf_print "  - DNS: skipped (${why})"
    fi
  fi
  # The instance's ephemeral mode and its reset switch, the facts status
  # prints for them; their error records are problems, in the summary.
  if [ "$DG_EPH" = 1 ]; then
    hf_print "  - Mode: ephemeral (one job per registration)"
    if [ "$DG_RESET_VM" = 1 ]; then
      hf_print "  - VM reset: on (each re-register clones a fresh VM from ${INSTANCE}-base)"
    fi
  fi
  case "$DG_WATCHER" in
    off) ;;
    not-installed)
      hf_print "  - Route watcher: $(color_wrap 3 "NOT installed") (the automatic fallback does not cover sleep and wake)"
      ;;
    no-run)
      hf_print "  - Route watcher: installed (no run recorded yet)"
      ;;
    failed)
      hf_print "  - Route watcher: installed (last ran ${DG_WATCHER_MODE} at ${DG_WATCHER_RUN_AT}: $(color_wrap 3 FAILED))"
      ;;
    installed)
      hf_print "  - Route watcher: installed (last ran ${DG_WATCHER_MODE} at ${DG_WATCHER_RUN_AT}: ${DG_WATCHER_RESULT})"
      ;;
  esac
  case "$DG_SCALER" in
    off) ;;
    no-run) hf_print "  - Demand scaler: armed (no tick recorded yet)" ;;
    failed) hf_print "  - Demand scaler: last tick at ${DG_SCALER_AT}: $(color_wrap 3 FAILED) (${DG_SCALER_ACTION})" ;;
    ok) hf_print "  - Demand scaler: last tick at ${DG_SCALER_AT}: ${DG_SCALER_RESULT} (${DG_SCALER_ACTION})" ;;
  esac
  if [ "$DG_WEBHOOK" = 1 ]; then
    case "$DG_WEBHOOK_CONFIG" in
      missing)
        hf_print "  - Webhook receiver: agent ${DG_WEBHOOK_AGENT} (setup incomplete: no config)"
        ;;
      *)
        local recv
        case "$DG_WEBHOOK_RECEIVER" in
          listening) recv="receiver listening on 127.0.0.1:${DG_WEBHOOK_PORT}" ;;
          not-answering) recv="$(color_wrap 3 "receiver not answering") on 127.0.0.1:${DG_WEBHOOK_PORT}" ;;
          port-held) recv="$(color_wrap 3 "port held by another process") on 127.0.0.1:${DG_WEBHOOK_PORT}" ;;
          *) recv="receiver not checked" ;;
        esac
        [ "$DG_WEBHOOK_SECRET" = "missing" ] && recv="${recv}; secret missing"
        hf_print "  - Webhook receiver: agent ${DG_WEBHOOK_AGENT}, ${recv} (${DG_WEBHOOK_URL})"
        ;;
    esac
  fi
  hf_print ""
  hf_print "GitHub:"
  case "$DG_GROUP" in
    n/a)
      hf_print "  - Group: n/a (repository-scoped registration)"
      hf_print "  - Repositories in group: n/a (a repository-scoped runner serves only $(url_path "$DG_URL"))"
      ;;
    checked | not-checked)
      if [ -n "$DG_GROUP_NAME" ]; then
        list="${DG_GROUP_VIS} repositories"
        [ "$DG_GROUP_VIS" != selected ] || list="selected repositories"
        hf_print "  - Group: ${DG_GROUP_NAME} (${list}, public $([ "$DG_GROUP_PUB" = true ] && echo on || echo off))"
        case "$DG_GROUP_VIS" in
          selected)
            if [ "$DG_GROUP" = "not-checked" ]; then
              hf_print "  - Repositories in group: not checked (${DG_GROUP_WHY})"
            elif [ -z "$DG_REPOS" ]; then
              hf_print "  - Repositories in group: none (run 'bin/homefield adopt --repo <owner>/<repo>')"
            else
              list=""
              while IFS= read -r repo; do
                [ -n "$repo" ] || continue
                list="${list:+${list}, }${repo}"
              done <<<"$DG_REPOS"
              hf_print "  - Repositories in group: ${list}"
            fi
            ;;
          private) hf_print "  - Repositories in group: every private repository in the organization" ;;
          *) hf_print "  - Repositories in group: every repository in the organization" ;;
        esac
      else
        hf_print "  - Group: not checked (${DG_GROUP_WHY})"
      fi
      ;;
    *) hf_print "  - Group: skipped (${DG_GROUP_WHY:-${why}})" ;;
  esac
  [ "${HOMEFIELD_DIAGNOSE_SKIP_PREREQS:-}" = 1 ] || dg_render_prereqs
  n=${#DG_P_MSG[@]}
  if [ "$n" -eq 0 ]; then
    if [ "${#DG_WARN[@]}" -eq 0 ]; then
      hf_print "$(color_wrap 1 "Summary: healthy.")"
    else
      hf_print "$(color_wrap 1 "Summary: healthy as far as it could be checked.")"
    fi
  else
    if [ "$n" -eq 1 ]; then hf_print "$(color_wrap 3 "Summary: 1 problem found.")"; else hf_print "$(color_wrap 3 "Summary: ${n} problems found.")"; fi
    for ((i = 0; i < n; i++)); do
      hf_print "  $((i + 1)). $(color_wrap 3 "${DG_P_MSG[i]}")"
      [ -z "${DG_P_FIX[i]}" ] || hf_print "     Fix: ${DG_P_FIX[i]}"
    done
  fi
  for ((i = 0; i < ${#DG_WARN[@]}; i++)); do
    hf_print "  Note: ${DG_WARN[i]}"
  done
  if [ "$n" -eq 0 ]; then
    for ((i = 0; i < ${#DG_HINT[@]}; i++)); do
      hf_print "  Next: ${DG_HINT[i]}"
    done
  else
    hf_print "  The other failure modes: docs/runbook.md, \"Failure modes\"."
  fi
}

dg_render_json() {
  local i n first
  printf '{\n'
  printf '  "instance": %s,\n' "$(json_str "$INSTANCE")"
  if [ "${#DG_P_MSG[@]}" -eq 0 ]; then printf '  "healthy": true,\n'; else printf '  "healthy": false,\n'; fi
  printf '  "vm": {\n'
  printf '    "created": %s,\n' "$(json_bool "$DG_CREATED")"
  printf '    "status": %s,\n' "$(json_nstr "$DG_VM_STATUS")"
  printf '    "guest_checked": %s,\n' "$([ "$DG_GUEST" = checked ] && echo true || echo false)"
  printf '    "skipped_reason": %s,\n' "$(json_nstr "$DG_SKIP_WHY")"
  printf '    "isolation": {"state": %s, "detail": %s},\n' "$(json_str "$DG_ISO")" "$(json_nstr "$DG_ISO_WHY")"
  printf '    "loopback": {"state": %s, "detail": %s},\n' "$(json_str "$DG_LB")" "$(json_nstr "$DG_LB_DETAIL")"
  printf '    "registered": %s,\n' "$(json_bool "$DG_REG")"
  if [ "$DG_REG" = yes ]; then
    printf '    "runner": {"name": %s, "id": %s, "url": %s},\n' "$(json_nstr "$DG_NAME")" "$(json_nstr "$DG_ID")" "$(json_nstr "$DG_URL")"
  else
    printf '    "runner": null,\n'
  fi
  printf '    "on_github": {"state": %s, "status": %s, "busy": %s, "detail": %s},\n' \
    "$(json_str "$DG_GH")" "$(json_nstr "$DG_GH_STATUS")" "$(json_bool "$DG_GH_BUSY")" "$(json_nstr "$DG_GH_WHY")"
  printf '    "service": {"state": %s, "unit": %s},\n' "$(json_str "$DG_SVC")" "$(json_nstr "$DG_UNIT")"
  printf '    "version": %s,\n' "$(json_nstr "$DG_VER")"
  if [ "$DG_PKGS_STATE" = listed ]; then
    printf '    "extra_packages": %s,\n' "$(json_words "$DG_PKGS")"
  else
    printf '    "extra_packages": null,\n'
  fi
  printf '    "npm": %s,\n' "$(json_str "$DG_NPM")"
  printf '    "dns": {"state": %s, "servers": %s}\n' "$(json_str "$DG_DNS")" "$(json_words "$DG_DNS_SERVERS")"
  printf '  },\n'
  printf '  "github": {\n'
  printf '    "scope": %s,\n' "$(json_nstr "$DG_SCOPE")"
  printf '    "group": {"state": %s, "name": %s, "id": %s, "visibility": %s, "allows_public": %s, "repositories": ' \
    "$(json_str "$DG_GROUP")" "$(json_nstr "$DG_GROUP_NAME")" "$(json_nstr "$DG_GROUP_ID")" "$(json_nstr "$DG_GROUP_VIS")" "$(json_bool "$DG_GROUP_PUB")"
  if [ "$DG_GROUP_VIS" = selected ] && [ "$DG_GROUP" = checked ]; then json_lines "$DG_REPOS"; else printf null; fi
  printf ', "detail": %s}\n' "$(json_nstr "$DG_GROUP_WHY")"
  printf '  },\n'
  # The instance's ephemeral mode and its error records, the same facts the
  # human form prints as lines (and reports as problems).
  if [ "$DG_EPH" = 1 ]; then
    printf '  "ephemeral": {"reset_vm": %s, "reset_error": %s, "error": %s},\n' \
      "$([ "$DG_RESET_VM" = 1 ] && echo true || echo false)" \
      "$(json_nstr "$DG_RESET_ERR")" "$(json_nstr "$DG_EPH_ERR")"
  fi
  [ "$DG_CREATED" != yes ] || printf '  "homefield": %s,\n' "$(vm_version_json "$DG_BEHIND")"
  if [ "$DG_WATCHER" != off ]; then
    printf '  "route_watcher": {"state": %s, "last_run": %s, "last_mode": %s, "last_result": %s},\n' \
      "$(json_str "$DG_WATCHER")" "$(json_nstr "$DG_WATCHER_RUN_AT")" "$(json_nstr "$DG_WATCHER_MODE")" "$(json_nstr "$DG_WATCHER_RESULT")"
  fi
  if [ "$DG_SCALER" != off ]; then
    printf '  "demand_scaler": {"state": %s, "last_tick": %s, "last_result": %s, "last_action": %s},\n' \
      "$(json_str "$DG_SCALER")" "$(json_nstr "$DG_SCALER_AT")" "$(json_nstr "$DG_SCALER_RESULT")" "$(json_nstr "$DG_SCALER_ACTION")"
  fi
  if [ "$DG_WEBHOOK" = 1 ]; then
    printf '  "webhook": {"agent": %s, "config": %s, "secret": %s, "receiver": %s, "port": %s, "url": %s},\n' \
      "$(json_str "$DG_WEBHOOK_AGENT")" "$(json_str "$DG_WEBHOOK_CONFIG")" "$(json_nstr "$DG_WEBHOOK_SECRET")" "$(json_str "$DG_WEBHOOK_RECEIVER")" \
      "$(json_nstr "$DG_WEBHOOK_PORT")" "$(json_nstr "$DG_WEBHOOK_URL")"
  fi
  if [ "${HOMEFIELD_DIAGNOSE_SKIP_PREREQS:-}" != 1 ]; then
    printf '  "prerequisites": '
    dg_json_prereqs
    printf ',\n'
  fi
  printf '  "problems": ['
  n=${#DG_P_MSG[@]}
  first=1
  for ((i = 0; i < n; i++)); do
    [ "$first" = 1 ] || printf ','
    first=0
    printf '\n    {"check": %s, "message": %s, "fix": %s}' "$(json_str "${DG_P_CHECK[i]}")" "$(json_str "${DG_P_MSG[i]}")" "$(json_nstr "${DG_P_FIX[i]}")"
  done
  if [ "$n" -eq 0 ]; then printf '],\n'; else printf '\n  ],\n'; fi
  printf '  "warnings": ['
  n=${#DG_WARN[@]}
  first=1
  for ((i = 0; i < n; i++)); do
    [ "$first" = 1 ] || printf ', '
    first=0
    json_str "${DG_WARN[i]}"
  done
  printf '],\n'
  printf '  "hints": ['
  n=${#DG_HINT[@]}
  first=1
  for ((i = 0; i < n; i++)); do
    [ "$first" = 1 ] || printf ', '
    first=0
    json_str "${DG_HINT[i]}"
  done
  printf ']\n}\n'
}

# diagnose_single: one VM's report, prerequisites included; cmd_diagnose runs it
# for every VM by default and prints the prerequisites once instead.
diagnose_single() {
  local json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      *) die "diagnose: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  dg_reset
  dg_collect_prerequisites
  dg_collect_vm
  dg_collect_state
  dg_collect_version
  dg_collect_watcher
  dg_collect_sleep
  dg_collect_scaler
  dg_collect_webhook
  dg_collect_group
  if [ "$json" = 1 ]; then dg_render_json; else dg_render_human; fi
  [ "${#DG_P_MSG[@]}" -eq 0 ]
}

# diagnose_many <names> <json>: every VM on this Mac, each its own report as
# its own process (so one cannot affect the next), with the prerequisites
# collected and printed once because they do not differ per instance. The JSON
# form wraps the single-VM objects: instances, healthy, prerequisites, vms.
diagnose_many() {
  local names="$1" json="$2" name rc=0 first=1 i fails=0 out child_rc=0
  preflight_collect
  for ((i = 0; i < ${#PF_NAME[@]}; i++)); do
    [ "${PF_LEVEL[i]}" != fail ] || fails=$((fails + 1))
  done
  if [ "$json" = 1 ]; then
    printf '{\n'
    printf '  "instances": ['
    first=1
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      [ "$first" = 1 ] || printf ', '
      first=0
      json_str "$name"
    done <<<"$names"
    printf '],\n'
    # healthy needs every run's answer, so collect their objects first.
    local vms="" sep=""
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      child_rc=0
      out="$(HOMEFIELD_DIAGNOSE_SKIP_PREREQS=1 instance_command "$name" diagnose --json)" || child_rc=$?
      [ "$child_rc" = 0 ] || rc=1
      # A child that died before it rendered (a refused command, a killed
      # process) leaves nothing to wrap: an empty entry would make the
      # whole document invalid JSON, so the failure is reported as an
      # object instead.
      if [ -z "$out" ]; then
        [ "$child_rc" = 0 ] && why="no output" || why="exit ${child_rc}"
        out="{\"instance\": $(json_str "$name"), \"error\": $(json_str "the report could not be collected ($why)")}"
      fi
      vms="${vms}${sep}${out}"
      sep=",
"
    done <<<"$names"
    if [ "$fails" != 0 ]; then rc=1; fi
    printf '  "healthy": %s,\n' "$([ "$rc" = 0 ] && echo true || echo false)"
    printf '  "prerequisites": '
    dg_json_prereqs
    printf ',\n'
    printf '  "vms": [\n%s\n  ]\n}\n' "$vms"
    return "$rc"
  fi
  dg_render_prereqs
  first=1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$first" = 1 ] || hf_print ""
    first=0
    HOMEFIELD_DIAGNOSE_SKIP_PREREQS=1 instance_command "$name" diagnose || rc=1
  done <<<"$names"
  if [ "$fails" != 0 ]; then
    hf_print --stderr "homefield: ${fails} prerequisite check(s) failed above; they affect every VM on this Mac."
    rc=1
  fi
  return "$rc"
}

cmd_diagnose() {
  local json=0 opts=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; opts+=(--json); shift ;;
      *) die "diagnose: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  local list="" name n=0
  if [ "$EXPLICIT_INSTANCE" = 0 ] && list="$(vm_instances)"; then
    while IFS= read -r name; do
      [ -z "$name" ] || n=$((n + 1))
    done <<<"$list"
    case "$n" in
      0)
        diagnose_single "${opts[@]+"${opts[@]}"}"
        return
        ;;
      1)
        while IFS= read -r name; do [ -z "$name" ] || break; done <<<"$list"
        INSTANCE="$name"
        diagnose_single "${opts[@]+"${opts[@]}"}"
        return
        ;;
    esac
    diagnose_many "$list" "$json"
    return
  fi
  # Explicit --instance, or a Lima that cannot be asked: the single report,
  # whose own messages stand (and include the prerequisites).
  diagnose_single "${opts[@]+"${opts[@]}"}"
}
