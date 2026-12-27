#!/usr/bin/env bash
# The re-register command: ephemeral re-registration, its --watch loop, and the
# --reset-vm cycle that clones a fresh VM from the base.

# RESET_BASE: the base VM's name for INSTANCE, set by check_reset_base, which
# dies when the derived name is not a Lima instance name (check_instance's
# rules: the base adds "-base", so a 76-character --instance would overflow).
RESET_BASE=""
check_reset_base() {
  RESET_BASE="${INSTANCE}-base"
  local re='^[A-Za-z0-9]+([._-][A-Za-z0-9]+)*$'
  [[ "$RESET_BASE" =~ $re && ${#RESET_BASE} -le 76 ]] ||
    die "--reset-vm: the base VM would be named ${RESET_BASE}, which is not a valid Lima instance name (is --instance too long?); use a shorter --instance"
}

# reset_effective: whether this re-register should reset the VM: the command's
# --reset-vm/--no-reset-vm override (HOMEFIELD_RESET_VM, exported so it reaches
# the per-VM processes vm_dispatch runs for a multi-VM re-register), else the
# instance state (reset_vm=, saved by install/upgrade).
reset_effective() {
  if [ -n "${HOMEFIELD_RESET_VM:-}" ]; then
    printf '%s' "$HOMEFIELD_RESET_VM"
  else
    state_get reset_vm
  fi
}

# autostart_remember / autostart_restore: `limactl delete` takes the VM out of
# start at login, and the clone that replaces it is not put back in (#381). The
# state file keeps autostart_restore=1 from before the delete until the entry is
# there again, so a clone that failed, or an enable that did, is made good by a
# later cycle. "Not registered" leaves a set record alone for the same reason.
# Neither fails the re-register: a runner that is online now matters more.
autostart_remember() {
  lima_autostart_registered "$INSTANCE" || return 0
  state_set autostart_restore 1 ||
    hf_print --stderr "homefield: warning: could not record that VM ${INSTANCE} starts at login; if it no longer does after the reset, run limactl autostart enable ${INSTANCE}"
}
autostart_restore() {
  [ "$(state_get autostart_restore)" = 1 ] || return 0
  # Both: Lima writes the entry before the step that can fail.
  if enable_autostart && lima_autostart_registered "$INSTANCE"; then
    state_set autostart_restore "" || true
  else
    hf_print --stderr "homefield: warning: VM ${INSTANCE} started at login before the reset and does not now; the next reset tries again (or run limactl autostart enable ${INSTANCE})"
  fi
}

# The reset stopped the VM, and launchd still had its job. A start fails until
# the job is gone, so the watch loop starts a VM stopped with this error again.
RESET_ERR_LAUNCHD="launchd still runs the VM; it was not deleted"

# reset_vm_cycle: the reset half of a re-register: stop the VM, delete it, and
# clone a fresh one from its base (<instance>-base, the unregistered VM install
# --reset-vm left behind; limactl clone refuses a running source, so a base a
# hand started is stopped first). Returns 0 when the fresh clone exists
# (stopped — the caller starts it), 1 when the reset was skipped with the old
# VM still there (the caller re-registers it as it is): the runner staying
# available matters more than the reset happening this cycle, and the next
# cycle retries. Returns 2 when the clone failed after the delete: the VM is
# then gone, the error is recorded for status, and the caller must not try to
# re-register — the next watch cycle (or a manual re-register) clones it again
# from the base, the retry the design allows, because the base is exactly what
# it restores from.
reset_vm_cycle() {
  local base="$RESET_BASE" bs
  bs="$(vm_status_of "$base")" ||
    die "re-register: could not ask Lima about the base VM ${base}"
  if [ -z "$bs" ] || ! is_reset_base "$base"; then
    state_set reset_error "no reset base VM ${base} (install --ephemeral --reset-vm creates it)"
    log "warning: no reset base VM ${base}; re-registering ${INSTANCE} without the reset"
    return 1
  fi
  if [ "$bs" = "Running" ]; then
    log "stopping the base VM ${base} (a clone needs it stopped)"
    if ! limactl stop "$base" </dev/null; then
      state_set reset_error "could not stop the base VM ${base}"
      log "warning: could not stop the base VM ${base}; re-registering ${INSTANCE} without the reset"
      return 1
    fi
  fi
  if ! limactl stop "$INSTANCE" </dev/null; then
    state_set reset_error "could not stop the VM to reset it"
    log "warning: could not stop VM ${INSTANCE} for the reset; re-registering without it"
    return 1
  fi
  # A job launchd still has would start the VM again during the delete (#370).
  if ! lima_autostart_unload "$INSTANCE"; then
    state_set reset_error "$RESET_ERR_LAUNCHD"
    log "warning: launchd still runs VM ${INSTANCE} and would restart it during the delete; re-registering without the reset"
    return 1
  fi
  autostart_remember
  if ! limactl delete -f "$INSTANCE" </dev/null; then
    # The entry was not lost, so nothing is left to restore.
    if lima_autostart_registered "$INSTANCE"; then state_set autostart_restore "" || true; fi
    state_set reset_error "could not delete the VM to reset it"
    log "warning: could not delete VM ${INSTANCE} for the reset; re-registering without it"
    return 1
  fi
  if ! limactl clone --start=false "$base" "$INSTANCE" </dev/null; then
    state_set ephemeral_error "reset: clone from ${base} failed; the VM is gone"
    log "reset: could not clone VM ${INSTANCE} from ${base}; the next watch cycle clones it again (or run bin/homefield re-register --instance ${INSTANCE})"
    return 2
  fi
  # The clone inherited the base's config, reset-base marker included; a
  # working VM that looks like a base would be skipped by vm_instances.
  strip_base_marker "$INSTANCE"
  vm_version_from_base
  state_set reset_error ""
  log "cloned a fresh VM ${INSTANCE} from ${base}"
  return 0
}

# re_register_single: fetches a fresh one-hour registration token on the host
# and pipes it on stdin to provision.sh re-register, then waits for online.
# On any failure, records ephemeral_error so homefield status reports it
# visibly offline rather than silently dead.
# With the reset on (reset_effective), the re-register runs on a fresh clone:
# stop, delete, clone from <instance>-base (reset_vm_cycle), start, register.
# A VM that is already gone is cloned from the base first; a reset that cannot
# run (no base, or a step failed before the delete) is skipped and the old VM
# is re-registered as it is.
re_register_single() {
  local recovery=0
  [ "$(state_get ephemeral)" = "1" ] ||
    die "re-register: ${INSTANCE} is not configured in ephemeral mode"
  # The base's name is derived here too (the recovery clone below uses it), so
  # a reset switch set by hand for an instance whose <instance>-base is not a
  # Lima name stops here instead of failing at the clone.
  if [ "$(reset_effective)" = "1" ]; then
    check_reset_base
  fi
  check_host
  vm_lookup
  if [ -z "$VM_STATUS" ]; then
    # The recovery clone runs only with the reset on: without it the VM is
    # simply gone, and the base (whose name check_reset_base derives) is
    # never touched — a stale RESET_BASE from an earlier VM in a multi-VM
    # watch must not be queried here (#328).
    if [ "$(reset_effective)" != "1" ]; then
      die "no VM ${INSTANCE}; run bin/homefield install --ephemeral"
    fi
    local bs=""
    bs="$(vm_status_of "$RESET_BASE")" ||
      die "re-register: could not ask Lima about the base VM $RESET_BASE"
    if [ -z "$bs" ] || ! is_reset_base "$RESET_BASE"; then
      die "no VM ${INSTANCE} and no reset base VM ${RESET_BASE}; run bin/homefield install --ephemeral"
    fi
    # A clone refuses a running source, so a base a hand started is stopped
    # first — the same thing reset_vm_cycle does for its clone (#328).
    if [ "$bs" = "Running" ]; then
      log "stopping the base VM ${RESET_BASE} (a clone needs it stopped)"
      if ! limactl stop "$RESET_BASE" </dev/null; then
        state_set ephemeral_error "reset: could not stop the base VM ${RESET_BASE}"
        log "warning: could not stop the base VM ${RESET_BASE}; the next watch cycle retries"
        return 1
      fi
    fi
    log "VM ${INSTANCE} is gone; cloning it from the base VM $RESET_BASE"
    if ! limactl clone --start=false "$RESET_BASE" "$INSTANCE" </dev/null; then
      state_set ephemeral_error "reset: clone from $RESET_BASE failed"
      log "reset: could not clone VM ${INSTANCE} from $RESET_BASE; the next watch cycle retries (or run bin/homefield re-register --instance ${INSTANCE})"
      return 1
    fi
    strip_base_marker "$INSTANCE"
    vm_version_from_base
    state_set reset_error ""
    recovery=1
  fi
  ensure_vm "" ""

  if is_job_running; then
    die "re-register: a job is running on ${INSTANCE}; try again when it is idle"
  fi

  # fresh_vm: the token below goes only into a VM this run cloned fresh from
  # the base — the recovery clone, or a reset cycle that completed. A reset
  # that was skipped (a step failed before the delete) leaves the old VM, and
  # a re-register without the reset never clones: both would re-register in
  # place, and a VM that has been registered may have run jobs the host never
  # sees, so neither may take a token.
  local fresh_vm=0
  if [ "$recovery" = 1 ]; then
    fresh_vm=1
  elif [ "$(reset_effective)" = "1" ]; then
    # The clone is stopped; the re-register below configures it. A skipped
    # reset (no base, or a step failed before the delete) leaves the old VM in
    # place, stopped or running; ensure_vm covers both. A clone that failed
    # after the delete (2) leaves the VM gone: return nonzero so a one-shot
    # re-register fails visibly while the watch loop stays alive — its next
    # cycle takes the recovery path above and clones the VM back.
    local cycle_rc=0
    reset_vm_cycle || cycle_rc=$?
    if [ "$cycle_rc" = 2 ]; then
      return 1
    fi
    if [ "$cycle_rc" = 0 ]; then
      fresh_vm=1
    fi
    ensure_vm "" ""
  else
    state_set reset_error ""
  fi
  # After the start, as install does it: with the entry there, limactl start
  # goes through launchd, and a launchd problem would keep the runner down.
  [ "$fresh_vm" != 1 ] || autostart_restore
  verify_isolation

  local url="" name="" group="" label=""
  url="$(state_get ephemeral_url)"
  name="$(state_get ephemeral_name)"
  group="$(state_get ephemeral_group)"
  label="$(state_get ephemeral_label)"
  if [ -z "$url" ] || [ -z "$name" ]; then
    local r_url="" r_name=""
    { IFS= read -r r_url || true; IFS= read -r r_name || true; } < <(runner_setting gitHubUrl agentName 2>/dev/null || true)
    [ -n "$url" ] || url="$r_url"
    [ -n "$name" ] || name="$r_name"
  fi
  [ -n "$url" ] || die "re-register: could not determine registration URL for ${INSTANCE}"

  # The re-register puts a registration token into the VM (on stdin, but it
  # reaches config.sh through the provisioning process's environment). A VM
  # that has run jobs may hold a root process the job left behind, and such
  # a process can read that environment — and once a runner has been
  # registered, the host cannot know whether jobs ran. So the token goes
  # only into the fresh clone the reset paths above made; re-registering the
  # old VM in place is refused even when its _work is absent, because a VM
  # that has run jobs can delete that directory (the job's root owns it) and
  # its answer is not a boundary.
  if [ "$fresh_vm" != 1 ]; then
    # Return, not die: a reset that was skipped for a transient reason (a
    # stop or delete that failed) reaches here every cycle, and a die would
    # end the whole re-register --watch process — and with it every other
    # runner it watches. The refusal itself stands: no token goes into the
    # retained VM. The one-shot command exits 1 with the same message.
    hf_print --stderr "homefield: re-register: ${INSTANCE} would be re-registered in place; a VM that has been registered may have run jobs (a job's leftover root process could read the token from the provisioning process), so a registration token only goes into a VM this command clones fresh from the base. Re-register with the reset on: bin/homefield re-register --reset-vm --instance ${INSTANCE} (the base install --ephemeral --reset-vm creates), or reset + install: bin/homefield reset --instance ${INSTANCE}, then bin/homefield install --ephemeral --instance ${INSTANCE} --url ${url}"
    return 1
  fi
  # The clone's own _work probe is the second line: the base was cloned
  # before any job, so a _work on the clone means the base has run jobs or
  # was tampered with, and no token goes in.
  local ran_rc=0
  ran_jobs || ran_rc=$?
  case "$ran_rc" in
    0)
      die "re-register: the fresh clone for ${INSTANCE} already has a _work directory, so the base VM it was cloned from has run jobs or was changed; a registration token must not go into it. Rebuild the base: bin/homefield reset --instance ${INSTANCE} (it deletes the base too), then bin/homefield install --ephemeral --reset-vm --instance ${INSTANCE} --url ${url}"
      ;;
    2)
      die "re-register: could not ask whether ${INSTANCE} has run jobs; a registration token must not go into a VM this command cannot check (is it running?)"
      ;;
  esac

  local token=""
  if ! token="$(get_token registration "$url")"; then
    state_set ephemeral_error "token fetch failed"
    die "re-register: could not fetch registration token for ${url}"
  fi

  local env=()
  env+=(RUNNER_URL="$url" RUNNER_EPHEMERAL=1)
  [ -z "$label" ] || env+=(RUNNER_LABEL="$label")
  [ -z "$name" ] || env+=(RUNNER_NAME="$name")
  [ -z "$group" ] || env+=(RUNNER_GROUP="$group")
  # The job-cleanup switch follows the VM's saved state, so a re-register
  # keeps the hook (or its absence) exactly as install/upgrade left it: =1
  # re-adds the .env line if a hand edit lost it, =0 takes it back out.
  local job_cleanup=""
  job_cleanup="$(state_get job_cleanup)"
  [ -z "$job_cleanup" ] || env+=(RUNNER_JOB_CLEANUP="$job_cleanup")

  log "re-registering ephemeral runner ${INSTANCE} at ${url}"
  # Written before the token enters the guest, not after provisioning
  # returns: a failure past the registration would exit here without the
  # record (see cmd_install's same write). The check is explicit because
  # the watch loop runs this function as `( re_register_single ) || ...`
  # (in a subshell, so a die ends the cycle, not the watch) — either way
  # errexit is off for the whole function, so a failed write must return,
  # not pass.
  if ! state_set ever_registered 1; then
    hf_print --stderr "homefield: re-register: could not record the registration for ${INSTANCE}; no token goes into the VM (fix the state directory: \$(state_file))"
    return 1
  fi
  if ! PROVISION_CMD=re-register run_provision "RUNNER_TOKEN=${token}"$'\n' "${env[@]}"; then
    token=""
    state_set ephemeral_error "re-registration failed"
    die "re-register: failed on ${INSTANCE}; runner left offline"
  fi
  token=""
  state_set ephemeral_error ""

  local registered_name=""
  { IFS= read -r registered_name || true; } < <(runner_setting agentName)
  wait_online "$url" "$registered_name" "${group:-homefield-ci}"
}

cmd_re_register() {
  local watch=0 interval="${HOMEFIELD_EPHEMERAL_POLL_INTERVAL:-10}" max_cycles=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --watch) watch=1; shift ;;
      --interval)
        [ $# -ge 2 ] || die "re-register: --interval needs seconds"
        interval="$2"; shift 2 ;;
      --max-cycles)
        [ $# -ge 2 ] || die "re-register: --max-cycles needs a count"
        max_cycles="$2"; shift 2 ;;
      --reset-vm) HOMEFIELD_RESET_VM=1; shift ;;
      --no-reset-vm) HOMEFIELD_RESET_VM=0; shift ;;
      *) die "re-register: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  [[ "$interval" =~ ^[0-9]+$ ]] || die "re-register: --interval must be a non-negative integer"
  [[ "$max_cycles" =~ ^[0-9]+$ ]] || die "re-register: --max-cycles must be a non-negative integer"
  # The override reaches the per-VM processes vm_dispatch runs for a
  # multi-VM re-register through the environment.
  export HOMEFIELD_RESET_VM

  if [ "$watch" = 0 ]; then
    vm_dispatch re-register re_register_single
    return
  fi

  local watch_vms=() list="" vm own_eph=0 original_instance="$INSTANCE"
  [ "$(state_get ephemeral)" = "1" ] && own_eph=1
  if [ "$EXPLICIT_INSTANCE" = 1 ]; then
    [ "$own_eph" = 1 ] ||
      die "re-register --watch: ${INSTANCE} is not configured in ephemeral mode"
    watch_vms=("$INSTANCE")
  else
    if list="$(vm_instances)"; then
      while IFS= read -r vm; do
        [ -n "$vm" ] || continue
        INSTANCE="$vm"
        [ "$(state_get ephemeral)" = "1" ] && watch_vms+=("$vm")
      done <<<"$list"
      # The instance this state describes is always watched, even when the
      # list found other ephemeral VMs: it may be absent (a failed reset
      # deletes one), and this watch is what clones it back from its base.
      if [ "$own_eph" = 1 ]; then
        local already=0
        if [ ${#watch_vms[@]} -gt 0 ]; then
          for vm in "${watch_vms[@]}"; do
            if [ "$vm" = "$original_instance" ]; then already=1; fi
          done
        fi
        if [ "$already" != 1 ]; then
          watch_vms+=("$original_instance")
          INSTANCE="$original_instance"
        fi
      fi
    elif [ "$own_eph" = 1 ]; then
      watch_vms=("$original_instance")
    fi
    [ ${#watch_vms[@]} -gt 0 ] ||
      die "re-register --watch: no ephemeral VM found"
  fi
  local cycle=0 st="" jrc=0
  while :; do
    cycle=$((cycle + 1))
    for vm in "${watch_vms[@]}"; do
      INSTANCE="$vm"
      st="$(vm_status)" ||
        die "could not ask Lima about VM ${INSTANCE}; stopping the watch loop"
      if [ -z "$st" ]; then
        # Gone (a failed reset deleted it, or a hand did): with the reset on,
        # the re-register clones it back from the base; without it there is
        # nothing to watch.
        if [ "$(reset_effective)" = "1" ]; then
          log "ephemeral runner ${INSTANCE} has no VM; cloning it from its base and re-registering"
          # In a subshell, so a die inside (a token fetch that failed, a
          # provisioning failure) ends this cycle's attempt only, not the
          # watch: the loop must outlive every VM it watches (#328). A failed
          # recovery clone returns nonzero without dying; the next cycle
          # retries it either way.
          ( re_register_single ) ||
            hf_print --stderr "homefield: warning: re-register of ${INSTANCE} failed; the next cycle retries"
        else
          hf_print --stderr "homefield: warning: ephemeral runner ${INSTANCE} has no VM; run bin/homefield install --ephemeral to bring it back"
        fi
      elif [ "$st" = "Stopped" ] && [ "$(reset_effective)" = 1 ] &&
        [ "$(state_get reset_error)" = "$RESET_ERR_LAUNCHD" ]; then
        log "ephemeral runner ${INSTANCE} was left stopped by a reset that could not finish; trying again"
        ( re_register_single ) ||
          hf_print --stderr "homefield: warning: re-register of ${INSTANCE} failed; the next cycle retries"
      elif [ "$st" != "Running" ]; then
        # Stopped (or suspended): the guest cannot be asked whether a job is
        # running — the probe would die — and a re-register has nothing to
        # work on until the VM runs. Wait for the next cycle (#328).
        hf_print --stderr "homefield: warning: ephemeral runner ${INSTANCE} is ${st}; waiting for it to run"
      else
        # job_running, not is_job_running: a VM that cannot be asked right
        # now (2) is a warning and a retry on the next cycle, not the end of
        # the watch (#328). is_job_running's die is for commands, which must
        # not act on an unknown answer; a daemon only waits.
        jrc=0
        job_running || jrc=$?
        if [ "$jrc" -ge 2 ]; then
          hf_print --stderr "homefield: warning: could not ask VM ${INSTANCE} whether a job is running; the next cycle retries"
        elif [ "$jrc" = 1 ] && ! runner_service_state; then
          log "ephemeral runner ${INSTANCE} finished a job; re-registering"
          # In a subshell for the same reason as above: a die inside (the
          # token fetch, the provisioning run) must not end the watch.
          ( re_register_single ) ||
            hf_print --stderr "homefield: warning: re-register of ${INSTANCE} failed; the next cycle retries"
        fi
      fi
    done
    if [ "$max_cycles" -gt 0 ] && [ "$cycle" -ge "$max_cycles" ]; then
      break
    fi
    [ "$interval" -eq 0 ] || sleep "$interval"
  done
}
