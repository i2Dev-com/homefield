#!/usr/bin/env bash
# The status, start and stop commands, and the runner report they share.

# runner_report_collect, then runner_report_human <verbose>: the runner half of a
# status/start report — the registration, GitHub's listing, the service — the
# ~40 lines the two reports share. "verbose" is start's form of the GitHub line (it names the status and
# points at the runners page when the runner is listed but not online).
# Leaves the answers in RR_NAME/RR_URL/RR_ID/RR_REMOVED/RR_UNKNOWN/RR_NOTREG/
# RR_SVC/RR_ON for the caller: status ends on a removed runner, start computes
# "taking jobs" from the service and the listing, and the not-registered extra
# line is start's, not status's. A guest that cannot be asked is reported as
# unknown, never read as "not registered" (#80).
# RR_* : one runner's facts, set by runner_report_collect and rendered by
# runner_report_human. RR_ASKFAIL is 1 when the VM could not be asked;
# RR_SVC is 1 when the service is not running; RR_ON is runner_on_github's
# code (3 and * are "not checked", which only start counts as unknown, via
# its own read of RR_ON).
RR_NAME="" RR_URL="" RR_ID="" RR_REMOVED=0 RR_NOTREG=0 RR_SVC=0 RR_ON=2 RR_ASKFAIL=0
runner_report_collect() {
  local reg=0 on=0
  RR_REMOVED=0; RR_NOTREG=0; RR_SVC=0; RR_ON=2; RR_ASKFAIL=0
  registered || reg=$?
  if [ "$reg" -ge 2 ]; then
    RR_ASKFAIL=1
    return 0
  fi
  if [ "$reg" = 1 ]; then
    RR_NOTREG=1
    return 0
  fi
  # Fewer than three lines read must reach the check below, not stop here.
  load_runner_settings
  # RS_NAME/RS_URL/RS_ID are lib/vm.sh's load_runner_settings' output.
  # shellcheck disable=SC2153
  RR_NAME="$RS_NAME" RR_URL="$RS_URL" RR_ID="$RS_ID"
  runner_on_github "$RR_URL" "$RR_ID" || on=$?
  RR_ON="$on"
  case "$on" in
    1) RR_REMOVED=1 ;;
    3)
      # start counts an unproven GitHub answer as unknown; status's report
      # stands on its own and exits 0 (its job/npm rows carry the unknowns).
      ;;
    *)
      ;;
  esac
  if runner_service_state; then
    RR_SVC=0
  else
    RR_SVC=1
  fi
  return 0
}

runner_report_human() {
  local verbose="$1"
  if [ "$RR_ASKFAIL" = 1 ]; then
    hf_print "runner: unknown (could not ask the VM)"
    return 0
  fi
  if [ "$RR_NOTREG" = 1 ]; then
    hf_print "runner: not registered"
    return 0
  fi
  if [ -n "$RR_NAME" ] && [ -n "$RR_URL" ]; then
    hf_print "runner: ${RR_NAME}, registered at ${RR_URL}"
  else
    # The registration exists (.runner is there) but its details could not be
    # read just now; the rest of the report still stands on its own, and the
    # GitHub ask needs an id.
    hf_print "runner: registered, but its details could not be read"
  fi
  case "$RR_ON" in
    0)
      if [ "$verbose" = verbose ]; then
        hf_print "github: listed (${RUNNER_GH_STATUS})"
        if [ "$RUNNER_GH_STATUS" != online ]; then
          hf_print "  GitHub lists it, but not online (${RUNNER_GH_STATUS}): check $(runners_page "$RR_URL")"
        fi
      else
        hf_print "github: listed"
      fi
      ;;
    1)
      hf_print "github: NOT listed: GitHub removes runners that have not connected for more than 14 days."
      hf_print "  Register it again: $(removed_recovery "$RR_URL" "$RR_NAME")"
      ;;
    3)
      hf_print "github: not checked (timed out after ${GH_TIMEOUT}s; the network may be down)"
      ;;
    *)
      if [ -n "$RR_ID" ]; then
        hf_print "github: not checked (needs gh with admin access to ${RR_URL})"
      else
        hf_print "github: not checked (no runner id in the VM's settings)"
      fi
      ;;
  esac
  if [ "$RR_SVC" = 0 ]; then
    hf_print "service: running"
  else
    hf_print "service: NOT running (${SERVICE_UNIT:-no service installed})"
  fi
  return 0
}

# ST_* : one VM's status facts, collected by st_collect and rendered by
# st_render_human / st_render_json, so the human and the --json form say the
# same thing. ST_REG is yes/no/unknown; ST_GH is listed/not_listed/timeout/
# not_checked; ST_SVC running/not_running; ST_JOB and ST_NPM carry unknown.
ST_CREATED="" ST_STATUS="" ST_REG="unknown" ST_GH="not_checked" ST_GH_STATUS=""
ST_SVC="unknown" ST_UNIT="" ST_JOB="unknown" ST_VER="" ST_NPM="unknown"
ST_PKGS_STATE="unknown" ST_PKGS="" ST_ASKFAIL=0 ST_REMOVED=0
ST_LB_STATE="unknown" ST_LB_DETAIL=""
ST_DARK=0 ST_DARK_URL="" ST_DARK_DAYS="" ST_BEHIND=0

# st_collect_dark: a stopped VM cannot be asked for its runner, but the demand
# scaler recorded it before it stopped the VM. GitHub removes a runner that
# stays away too long, and a VM that is down is exactly that one (#368).
st_collect_dark() {
  local on=0
  scale_dark_lookup "$INSTANCE" || return 0
  ST_DARK=1 ST_DARK_URL="$DARK_HIT_URL" ST_DARK_DAYS="$DARK_HIT_DAYS"
  runner_on_github "$DARK_HIT_URL" "$DARK_HIT_ID" || on=$?
  case "$on" in
    0) ST_GH="listed"; ST_GH_STATUS="$RUNNER_GH_STATUS" ;;
    1) ST_GH="not_listed"; ST_REMOVED=1 ;;
    3) ST_GH="timeout" ;;
    *) ST_GH="not_checked" ;;
  esac
}

st_collect() {
  ST_CREATED=""; ST_STATUS=""; ST_REG="unknown" ST_GH="not_checked" ST_GH_STATUS=""
  ST_SVC="unknown" ST_UNIT="" ST_JOB="unknown" ST_VER="" ST_NPM="unknown"
  ST_PKGS_STATE="unknown" ST_PKGS=""; ST_ASKFAIL=0; ST_REMOVED=0
  ST_LB_STATE="unknown"; ST_LB_DETAIL=""
  ST_DARK=0; ST_DARK_URL=""; ST_DARK_DAYS=""; ST_BEHIND=0
  # The runner's details too: fleet status collects several VMs in one
  # process, and a name, URL or id read for a previous VM must not stand in
  # for this one's when it cannot be asked.
  ST_NAME=""; ST_URL=""; ST_ID=""
  local job=0 npm=0
  # Always 0: the ask-fail case is ST_STATUS empty (a `return 1` here would
  # end status_single under set -e, before it renders anything).
  if ! ST_STATUS="$(vm_status)"; then
    ST_STATUS=""
    return 0
  fi
  if [ -z "$ST_STATUS" ]; then
    ST_CREATED="no"
    return 0
  fi
  ST_CREATED="yes"
  # From this Mac's records, so a stopped VM answers too (#379).
  if vm_version_behind; then ST_BEHIND=1; fi
  if [ "$ST_STATUS" != "Running" ]; then
    [ "$ST_STATUS" != "Stopped" ] || st_collect_dark
    return 0
  fi
  loopback_recorded_state
  ST_LB_STATE="$LB_RECORDED_STATE"
  ST_LB_DETAIL="$LB_RECORDED_DETAIL"
  runner_report_collect
  ST_ASKFAIL="$RR_ASKFAIL"; ST_REMOVED="$RR_REMOVED"
  if [ "$RR_ASKFAIL" = 0 ] && [ "$RR_NOTREG" = 0 ]; then
    ST_REG="yes"
    ST_NAME="$RR_NAME" ST_URL="$RR_URL" ST_ID="$RR_ID"
    case "$RR_ON" in
      0) ST_GH="listed"; ST_GH_STATUS="$RUNNER_GH_STATUS" ;;
      1) ST_GH="not_listed" ;;
      3) ST_GH="timeout" ;;
      *) ST_GH="not_checked" ;;
    esac
    if [ "$RR_SVC" = 0 ]; then ST_SVC="running"; else ST_SVC="not_running"; fi
    ST_UNIT="${SERVICE_UNIT:-}"
    ST_VER="$(runner_version)"
    # The probe's failure is absorbed: the original printed its (empty)
    # output inside echo, so a guest that cannot be asked never aborted the
    # report, and the JSON form renders the same facts it does.
    ST_PKGS="$(runner_extra_packages)" || ST_PKGS=""
    ST_PKGS_STATE="listed"
    job_running || job=$?
    case "$job" in
      0) ST_JOB="running" ;;
      1) ST_JOB="idle" ;;
      *) ST_JOB="unknown" ;;
    esac
    npm_state || npm=$?
    case "$npm" in
      0) ST_NPM="ok" ;;
      1) ST_NPM="broken" ;;
      *) ST_NPM="unknown" ;;
    esac
  elif [ "$RR_ASKFAIL" = 0 ]; then
    ST_REG="no"
  fi
  return 0
}

st_render_ephemeral() {
  [ "$(state_get ephemeral)" = "1" ] || return 0
  hf_print "mode: ephemeral (one job per registration)"
  if [ "$(state_get reset_vm)" = "1" ]; then
    hf_print "vm reset: on (each re-register clones a fresh VM from ${INSTANCE}-base)"
  fi
  local reset_err=""
  reset_err="$(state_get reset_error)"
  if [ -n "$reset_err" ]; then
    hf_print "vm reset: ERROR (${reset_err}); the runner still re-registers; run homefield re-register --instance ${INSTANCE} to retry the reset"
  fi
  local eph_err=""
  eph_err="$(state_get ephemeral_error)"
  if [ -n "$eph_err" ]; then
    hf_print "ephemeral: ERROR (${eph_err}); run homefield re-register --instance ${INSTANCE}"
  elif [ "$ST_SVC" != "running" ] || [ "$ST_REG" = "no" ]; then
    hf_print "ephemeral: awaiting re-registration (homefield re-register --instance ${INSTANCE})"
  fi
}

# st_render_dark: the lines for a VM the demand scaler stopped.
st_render_dark() {
  local ago=""
  [ "$ST_DARK" = 1 ] || return 0
  case "$ST_DARK_DAYS" in
    '') ;;
    0) ago=" less than a day ago" ;;
    1) ago=" 1 day ago" ;;
    *) ago=" ${ST_DARK_DAYS} days ago" ;;
  esac
  hf_print "scaler: stopped it when idle${ago:+; its runner was last known online${ago}}"
  case "$ST_GH" in
    listed) hf_print "github: listed (${ST_GH_STATUS})" ;;
    not_listed)
      hf_print "github: NOT listed: GitHub removes runners that have not connected for more than 14 days."
      hf_print "  Register it again: $(removed_recovery "$ST_DARK_URL" "")"
      return 0
      ;;
    timeout) hf_print "github: not checked (timed out after ${GH_TIMEOUT}s; the network may be down)" ;;
    *) hf_print "github: not checked (needs gh with admin access to ${ST_DARK_URL})" ;;
  esac
  # The scaler should have woken it by now; past that, the owner has to.
  if [ -n "$ST_DARK_DAYS" ] && [ "$ST_DARK_DAYS" -gt "$SCALE_KEEPALIVE_DAYS" ]; then
    hf_print "  GitHub removes a runner after 14 days without connecting: bin/homefield start --instance ${INSTANCE}"
  fi
}

st_render_human() {
  if [ -z "$ST_CREATED" ] && [ -z "$ST_STATUS" ]; then
    hf_print "VM ${INSTANCE}: unknown (could not ask Lima)"
    return 1
  fi
  if [ "$ST_CREATED" = "no" ]; then
    hf_print "VM ${INSTANCE}: not created"
    return 0
  fi
  hf_print "VM ${INSTANCE}: ${ST_STATUS}"
  if [ "$ST_STATUS" != "Running" ]; then
    st_render_dark
    [ "$ST_BEHIND" = 0 ] || hf_print "homefield: $(vm_version_note)"
    return 0
  fi
  case "$ST_LB_STATE" in
    verified) hf_print "loopback: verified" ;;
    not-verified) hf_print "loopback: not verified" ;;
    skipped) hf_print "loopback: not verified (${ST_LB_DETAIL})" ;;
    stale) hf_print "loopback: stale (${ST_LB_DETAIL})" ;;
    open) hf_print "loopback: OPEN (${ST_LB_DETAIL})" ;;
    unknown) ;;
    *) hf_print "loopback: ${ST_LB_STATE}${ST_LB_DETAIL:+ (${ST_LB_DETAIL})}" ;;
  esac
  if [ "$ST_ASKFAIL" = 1 ]; then
    hf_print "runner: unknown (could not ask the VM)"
    return 1
  fi
  if [ "$ST_REG" = "no" ]; then
    hf_print "runner: not registered"
    st_render_ephemeral
    return 0
  fi
  if [ -n "$ST_NAME" ] && [ -n "$ST_URL" ]; then
    hf_print "runner: ${ST_NAME}, registered at ${ST_URL}"
  else
    hf_print "runner: registered, but its details could not be read"
  fi
  case "$ST_GH" in
    listed) hf_print "github: listed" ;;
    not_listed)
      hf_print "github: NOT listed: GitHub removes runners that have not connected for more than 14 days."
      hf_print "  Register it again: $(removed_recovery "$ST_URL" "$ST_NAME")"
      ;;
    timeout) hf_print "github: not checked (timed out after ${GH_TIMEOUT}s; the network may be down)" ;;
    not_checked)
      if [ -n "$ST_ID" ]; then
        hf_print "github: not checked (needs gh with admin access to ${ST_URL})"
      else
        hf_print "github: not checked (no runner id in the VM's settings)"
      fi
      ;;
  esac
  if [ "$ST_SVC" = "running" ]; then
    hf_print "service: running"
  else
    hf_print "service: NOT running (${ST_UNIT:-no service installed})"
  fi
  st_render_ephemeral
  # The watcher is per-Mac, but it acts on this VM's routing only when the
  # automatic fallback is on, so the line belongs in this VM's report then:
  # whether the agent is installed and what the last run did.
  if [ "$(state_get auto_route)" = "1" ]; then
    route_watcher_status_line
    # The fallback's pending restores (#342): entries still in autoflip are
    # routed repositories on hosted runners. status renders its watcher facts
    # for a Running VM only (st_collect returns before the settings read for
    # anything else), so an entry here is a wake or start's restore that did
    # not land while the VM is up — the silent hosted downgrade this line
    # exists to surface. A stopped VM's entries are the documented wait for
    # the next start; diagnose is the surface that reports on those.
    if [ -n "$ST_URL" ] && pending_restore_count "$ST_URL"; then
      if [ "$PENDING_RESTORE" -gt 0 ]; then
        local w="repositories" verb="are"
        if [ "$PENDING_RESTORE" = 1 ]; then w="repository"; verb="is"; fi
        hf_print "pending restore: ${PENDING_RESTORE} ${w} ${verb} still on hosted runners while this VM is up (a wake or start's restore did not land; bin/homefield start --instance ${INSTANCE} or the demand scaler's next tick retries it)"
      fi
    fi
  fi
  case "$ST_JOB" in
    running) hf_print "job: running" ;;
    idle) hf_print "job: idle" ;;
    *) hf_print "job: unknown (could not ask the VM)" ;;
  esac
  [ "$ST_BEHIND" = 0 ] || hf_print "homefield: $(vm_version_note)"
  hf_print "runner version: $ST_VER"
  case "$ST_NPM" in
    ok) hf_print "npm: ok" ;;
    broken)
      hf_print "npm: BROKEN (a runner self-update can flatten the externals symlinks; docs/runbook.md, \"Runner updates\")"
      ;;
    *) hf_print "npm: unknown (could not ask the VM)" ;;
  esac
  hf_print "extra packages: $ST_PKGS"
  [ -n "$ST_URL" ] && hf_print "labels: see $(runners_page "$ST_URL") (not stored in the VM)"
  return 0
}

st_render_json() {
  printf '{\n'
  printf '  "instance": %s,\n' "$(json_str "$INSTANCE")"
  local healthy=true
  if [ -z "$ST_CREATED" ] && [ -z "$ST_STATUS" ]; then
    healthy=false
  elif [ "$ST_CREATED" = "no" ]; then
    : # a VM that does not exist is a clean answer, as the human form's exit 0
  elif [ "$ST_ASKFAIL" = 1 ] || [ "$ST_REMOVED" = 1 ]; then
    healthy=false
  elif [ "$ST_REG" = yes ] && { [ "$ST_JOB" = unknown ] || [ "$ST_NPM" != ok ]; }; then
    healthy=false
  fi
  printf '  "healthy": %s,\n' "$healthy"
  printf '  "vm": {"created": %s, "status": %s},\n' \
    "$(json_bool "$ST_CREATED")" "$(json_nstr "$ST_STATUS")"
  local reg_json=null
  if [ "$ST_REG" = yes ]; then reg_json=true; elif [ "$ST_REG" = no ]; then reg_json=false; fi
  printf '  "registered": %s,\n' "$reg_json"
  if [ "$ST_REG" = yes ]; then
    printf '  "runner": {"name": %s, "url": %s, "id": %s},\n' \
      "$(json_nstr "$ST_NAME")" "$(json_nstr "$ST_URL")" "$(json_nstr "$ST_ID")"
  else
    printf '  "runner": null,\n'
  fi
  printf '  "on_github": {"state": %s, "status": %s},\n' \
    "$(json_str "$ST_GH")" "$(json_nstr "$ST_GH_STATUS")"
  printf '  "service": {"state": %s, "unit": %s},\n' \
    "$(json_str "$ST_SVC")" "$(json_nstr "$ST_UNIT")"
  # The ephemeral mode and its errors, the facts st_render_ephemeral prints
  # for the human form: the reset switch, both error records, and whether
  # the runner is waiting for its next registration. Absent when the
  # instance is not an ephemeral runner.
  if [ "$(state_get ephemeral)" = "1" ]; then
    local awaiting=false
    if [ "$ST_SVC" != "running" ] || [ "$ST_REG" = "no" ]; then awaiting=true; fi
    printf '  "ephemeral": {"reset_vm": %s, "reset_error": %s, "error": %s, "awaiting_reregistration": %s},\n' \
      "$([ "$(state_get reset_vm)" = 1 ] && echo true || echo false)" \
      "$(json_nstr "$(state_get reset_error)")" \
      "$(json_nstr "$(state_get ephemeral_error)")" \
      "$awaiting"
  fi
  printf '  "job": {"state": %s},\n' "$(json_str "$ST_JOB")"
  printf '  "version": %s,\n' "$(json_nstr "$ST_VER")"
  [ "$ST_CREATED" != yes ] || printf '  "homefield": %s,\n' "$(vm_version_json "$ST_BEHIND")"
  printf '  "npm": %s,\n' "$(json_str "$ST_NPM")"
  if [ "$ST_PKGS_STATE" = listed ]; then
    printf '  "extra_packages": %s,\n' "$(json_words "$ST_PKGS")"
  else
    printf '  "extra_packages": null,\n'
  fi
  if [ "$(state_get auto_route)" = "1" ]; then
    printf '  "route_watcher": %s,\n' "$(route_watcher_json)"
    # The pending restores (#342): the count of autoflip entries still
    # waiting, or null when the runner's URL is unknown (the scope the
    # entries are matched against cannot be read).
    if [ -n "$ST_URL" ] && pending_restore_count "$ST_URL"; then
      printf '  "pending_restore": %s,\n' "$PENDING_RESTORE"
    else
      printf '  "pending_restore": null,\n'
    fi
  fi
  printf '  "loopback": {"state": %s, "detail": %s}\n' \
    "$(json_str "$ST_LB_STATE")" "$(json_nstr "$ST_LB_DETAIL")"
  printf '}\n'
}

# status_single: one VM's report; vm_dispatch runs it for every VM by default.
status_single() {
  local json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      *) die "status: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  command -v limactl >/dev/null || die "Lima is not installed"
  st_collect
  local rc=0
  if [ "$json" = 1 ]; then
    st_render_json || rc=$?
  else
    st_render_human || rc=$?
  fi
  # The exit status is the human form's, and the JSON form's healthy carries
  # the same facts: 1 when Lima could not be asked, the VM could not be asked,
  # a job or npm state is unknown, the runner was removed from GitHub; 0 when
  # the VM does not exist (a clean answer).
  if [ -z "$ST_CREATED" ] && [ -z "$ST_STATUS" ]; then
    return 1
  fi
  [ "$ST_CREATED" = "no" ] && return 0
  # Before the VM's own state: a VM the scaler stopped can have lost its
  # runner too, and it is down either way.
  [ "$ST_REMOVED" = 0 ] || return 1
  [ "$ST_STATUS" = "Running" ] || return 0
  [ "$ST_ASKFAIL" = 0 ] || return 1
  [ "$ST_REG" = "yes" ] || return 0
  [ "$ST_JOB" != unknown ] || return 1
  [ "$ST_NPM" = ok ] || return 1
  return 0
}

# status_many <names> <json>: every VM on this Mac, each its own report as its
# own process (so one cannot affect the next), the human blocks headed by the
# instance name and the JSON form wrapping the single-VM objects: instances,
# healthy, vms -- the same shape diagnose --json wraps its reports in.
status_many() {
  local names="$1" json="$2" name rc=0 first=1 out child_rc=0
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
      out="$(instance_command "$name" status --json)" || child_rc=$?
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
    printf '  "healthy": %s,\n' "$([ "$rc" = 0 ] && echo true || echo false)"
    printf '  "vms": [\n%s\n  ]\n}\n' "$vms"
    return "$rc"
  fi
  first=1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$first" = 1 ] || hf_print ""
    first=0
    HOMEFIELD_ONE_OF_MANY=1 instance_command "$name" status || rc=1
  done <<<"$names"
  return "$rc"
}

cmd_status() {
  local json=0 opts=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; opts+=(--json); shift ;;
      *) die "status: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  local list="" name n=0
  if [ "$EXPLICIT_INSTANCE" = 0 ] && list="$(vm_instances)"; then
    while IFS= read -r name; do
      [ -z "$name" ] || n=$((n + 1))
    done <<<"$list"
    case "$n" in
      0)
        # Nothing found: INSTANCE's own report ("not created") says what to
        # do, as vm_dispatch's single-VM path did.
        status_single "${opts[@]+"${opts[@]}"}"
        return
        ;;
      1)
        # Exactly one: report THAT VM, the name vm_dispatch assigned (the
        # default name with one VM under another would report "not created").
        while IFS= read -r name; do [ -z "$name" ] || break; done <<<"$list"
        INSTANCE="$name"
        status_single "${opts[@]+"${opts[@]}"}"
        return
        ;;
    esac
    status_many "$list" "$json"
    return
  fi
  # Explicit --instance, or a Lima that cannot be asked: the single report.
  status_single "${opts[@]+"${opts[@]}"}"
}

# ── start / stop ────────────────────────────────────────────────────────────
# The VM lifecycle the failure mode needs. Until now only install, upgrade,
# uninstall and reset started or stopped a VM internally (ensure_vm,
# uninstall's deregister path), so diagnose named limactl for the most common
# "CI is not running" state. Starting a stopped VM does what ensure_vm's start
# does: `--tty=false`, and stdin closed. Booting
# is not the same fact as serving jobs, so start asks afterwards: registered,
# service running and GitHub listing it online. status's helpers answer both
# (runner_service_state, runner_on_github) and its GH_TIMEOUT bounds the GitHub
# ask. A runner often connects a few seconds after its VM is up, so a VM this
# command booted gets a short wait for it (start_wait_online); any other answer
# is reported at once. Read-only in the guest: nothing is provisioned or changed.

# start_wait_online: after a boot, with the runner's service running and GitHub
# listing the runner but not as online, ask GitHub again until it is online or
# START_ONLINE_WAIT seconds are over (#384). Leaves the last answer in RR_ON and
# RUNNER_GH_STATUS, where runner_report_collect put the first. Not for a start the
# demand scaler makes: it waits by its own settings afterwards
# (wake_runner_ready). Returns 1 when an ephemeral runner that GitHub listed is
# gone: it took its one job meanwhile, which is not the 14-day removal
# runner_report_human would name. Both values can be overridden by the
# environment, for the tests.
START_ONLINE_WAIT=${START_ONLINE_WAIT:-60}
START_ONLINE_INTERVAL=${START_ONLINE_INTERVAL:-5}
start_wait_online() {
  local deadline
  [ "${HOMEFIELD_SCALE_INSTALL:-}" != 1 ] || return 0
  [ "$RR_ASKFAIL" = 0 ] && [ "$RR_NOTREG" = 0 ] || return 0
  [ "$RR_SVC" = 0 ] && [ "$RR_ON" = 0 ] && [ "$RUNNER_GH_STATUS" != online ] || return 0
  log "waiting for the runner to come online (up to ${START_ONLINE_WAIT} s)"
  deadline=$((SECONDS + START_ONLINE_WAIT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    sleep "$START_ONLINE_INTERVAL"
    RR_ON=0
    runner_on_github "$RR_URL" "$RR_ID" || RR_ON=$?
    if [ "$RR_ON" = 0 ] && [ "$RUNNER_GH_STATUS" = online ]; then return 0; fi
    if [ "$RR_ON" = 1 ]; then
      [ "$(state_get ephemeral)" != 1 ] || return 1
      RR_REMOVED=1
      return 0
    fi
  done
}

# start_single / stop_single: one VM; vm_dispatch runs them for every VM by default.
start_single() {
  local route=0 booted=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --route-local) route=1; shift ;;
      *) die "start takes no options besides --instance and --route-local" ;;
    esac
  done
  check_host
  vm_lookup
  [ -n "$VM_STATUS" ] || die "no VM ${INSTANCE}; run bin/homefield install --instance ${INSTANCE} --url https://github.com/<org>[/<repo>]"
  if [ "$VM_STATUS" != "Running" ]; then
    log "starting VM ${INSTANCE}"
    limactl start --tty=false "$INSTANCE" </dev/null ||
      die "could not start VM ${INSTANCE} (Lima failed; docs/runbook.md, \"Failure modes\" names the states that keep it from booting)"
    booted=1
  fi
  hf_print "VM ${INSTANCE}: Running"
  # The guest answers only now; a VM that could not be asked is reported as
  # unknown, never read as "not registered" (#80).
  runner_report_collect
  if [ "$booted" = 1 ] && ! start_wait_online; then
    hf_print "runner: ${RR_NAME} took a job right after the boot, and GitHub removed it, as it does with an ephemeral runner after one job"
    hf_print "taking jobs: no"
    hf_print "  It needs a new registration. re-register --watch does that; without it, run: bin/homefield re-register --instance ${INSTANCE}"
    return 1
  fi
  runner_report_human verbose
  [ "$RR_ASKFAIL" = 0 ] || return 1
  if [ "$RR_NOTREG" = 1 ]; then
    hf_print "  Register it, then run this again: bin/homefield install --instance ${INSTANCE} --url https://github.com/<org>[/<repo>]"
    return 1
  fi
  local svc="$RR_SVC" on="$RR_ON" online=0
  # Online needs both answers: the service is listening and GitHub lists it as
  # online. Either one unproven keeps "taking jobs: yes" unsaid.
  if [ "$svc" = 0 ] && [ "$on" = 0 ] && [ "$RUNNER_GH_STATUS" = online ]; then
    online=1
  fi
  if [ "$online" = 0 ]; then
    hf_print "taking jobs: no"
    # One fix line per cause, so a booted VM that is not serving jobs says what
    # stands in the way instead of leaving it to status. The removed case (on=1)
    # already named its recovery above; this adds nothing to it.
    if [ "$svc" != 0 ]; then
      hf_print "  The runner's service is not running: bin/homefield upgrade --instance ${INSTANCE} (docs/runbook.md, \"Runner updates\")"
    fi
    if [ "$on" -eq 2 ] || [ "$on" -eq 3 ]; then
      hf_print "  GitHub was not asked, so online is unproven: bin/homefield status --instance ${INSTANCE}"
    fi
    return 1
  fi
  hf_print "taking jobs: yes"
  # The other half of the automatic fallback (#286): with --route-local, or
  # on every start of an --auto-route VM, the repositories a stop flipped to
  # hosted come back to local now that this runner is taking jobs again. A
  # restore that does not land keeps its entry for the next start and fails
  # the command, so scripts notice.
  if [ "$route" = 1 ] || [ "$(state_get auto_route)" = "1" ]; then
    route_start_restore "$RR_URL" "$RR_NAME" || return 1
  fi
  return 0
}

stop_single() {
  local route=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --route-hosted) route=1; shift ;;
      *) die "stop takes no options besides --instance and --route-hosted" ;;
    esac
  done
  command -v limactl >/dev/null || die "Lima is not installed: brew install lima"
  vm_lookup
  [ -n "$VM_STATUS" ] || die "no VM ${INSTANCE}; nothing to stop"
  if [ "$VM_STATUS" != "Running" ]; then
    hf_print "VM ${INSTANCE}: already ${VM_STATUS}, nothing to stop"
    # An explicit stop of a down VM is the same decision as a stop of a
    # running one: its line in the watcher's sleep-running record goes, so
    # the Mac's next wake does not start it again. A wake start that failed
    # leaves the VM Stopped with its line still in the record — the operator
    # stopping it by hand is what says it stays down. A drop that could not
    # get the record's lock is loud, not silent (see the stop below).
    if ! route_watcher_sleep_running_drop "$INSTANCE"; then
      hf_print --stderr "homefield: could not update the watcher's sleep record for ${INSTANCE}; the Mac's next wake may start it again — run the stop again"
    fi
    # The same for the demand scaler's own list, if it was the one that
    # stopped the VM.
    if ! scale_dark_forget "$INSTANCE"; then
      hf_print --stderr "homefield: could not update the demand scaler's record for ${INSTANCE}; it may start the VM again — run the stop again"
    fi
    return 0
  fi
  # A live job would be cancelled by the stop, so it is refused; a VM that
  # cannot be asked whether one is running fails closed (is_job_running dies,
  # nothing stopped, as upgrade and uninstall do).
  if is_job_running; then
    hf_print --stderr "homefield: a job is running on ${INSTANCE}; stopping now would cancel it"
    hf_print --stderr "  Try again when it is idle (bin/homefield status), or keep the repository on hosted runners: bin/homefield route hosted --repo <owner>/<repo>"
    return 1
  fi
  # The automatic fallback (#286): with --route-hosted, or on every stop of
  # an --auto-route VM, repositories routed to this runner go to hosted
  # before the VM stops, so queued jobs re-run on GitHub's runners instead
  # of waiting for a VM that is down. The stop itself is what was asked for,
  # so a fallback that cannot prove it should run still stops the VM — it
  # just says so and exits 1.
  local fallback_rc=0
  if [ "$route" = 1 ] || [ "$(state_get auto_route)" = "1" ]; then
    runner_report_collect
    if [ "$RR_ASKFAIL" = 1 ] || [ "$RR_NOTREG" = 1 ]; then
      hf_print --stderr "homefield: could not read ${INSTANCE}'s runner identity; the routed repositories stay as they are and jobs will queue while the VM is down"
      fallback_rc=1
    elif ! route_stop_fallback "$RR_URL" "$RR_NAME"; then
      fallback_rc=1
    fi
  fi
  log "stopping VM ${INSTANCE}: its runner takes no jobs until it starts again"
  limactl stop "$INSTANCE" </dev/null ||
    die "could not stop VM ${INSTANCE} (Lima failed; docs/runbook.md, \"Failure modes\")"
  hf_print "VM ${INSTANCE}: Stopped"
  # The stop was the operator's (or the scaler's) explicit decision that this
  # VM stays down: its line in the watcher's sleep-running record goes, so
  # the Mac's next wake does not start it again. Every stop path runs through
  # here — a plain stop, --route-hosted, `fleet stop`, and the demand
  # scaler's scale-to-zero (whose dark line is the wake-on-demand source that
  # may bring the VM back). A stop that failed never gets here, and a VM
  # with no line is already without one. A drop that could not get the
  # record's lock is loud, not silent: the wake eligibility is then
  # uncertain, and the operator should run the stop again.
  if ! route_watcher_sleep_running_drop "$INSTANCE"; then
    hf_print --stderr "homefield: could not update the watcher's sleep record for ${INSTANCE}; the Mac's next wake may start it again — run the stop again"
  fi
  return "$fallback_rc"
}

cmd_start() {
  vm_dispatch start start_single "$@"
}

cmd_stop() {
  vm_dispatch stop stop_single "$@"
}
