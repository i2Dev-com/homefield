#!/usr/bin/env bash
# The update command: detect, download, idle-gate, apply, verify and roll back.

UPD_CHECK=0
UPD_ALLOW_MINOR=0
UPD_AUTO=0
UPD_SCHEDULE=""
UPD_WORK=""
UPD_SWAPPED=0
# The watcher's startup-wake hold (route_watcher_update_hold_file): written
# before the daemons are reloaded, removed on every exit path. 0 when no
# hold was written (a failed write is best-effort, not a failure).
UPD_HOLD=0
# VMs the run has already upgraded to the new commit: a failure on a later VM
# rolls the tool back, and these go back to the old commit with it (#330).
UPD_UPGRADED=()

# update_cleanup: restores the backup if interrupted mid-transaction, removes
# the staging dir only when no un-restored backup remains, and releases the
# scale lock on every exit path — the trap is set right after the lock is
# taken, so a die cannot leave the scaler locked out (#330).
update_cleanup() {
  if [ -n "$UPD_WORK" ] && [ -d "$UPD_WORK" ]; then
    if [ "$UPD_SWAPPED" = 1 ] && [ -d "$UPD_WORK/backup" ]; then
      hf_print --stderr "homefield: update interrupted; restoring previous copy from ${UPD_WORK}/backup"
      if [ -e "$ROOT" ]; then
        mv "$ROOT" "$UPD_WORK/failed" 2>/dev/null || true
      fi
      if ! mv "$UPD_WORK/backup" "$ROOT" 2>/dev/null; then
        hf_print --stderr "homefield: could not restore ${ROOT}; backup preserved at ${UPD_WORK}/backup"
        scale_tick_lock_release || true
        return 0
      fi
      UPD_SWAPPED=0
      update_daemons_reload
    fi
    rm -rf "$UPD_WORK"
  fi
  if [ "$UPD_HOLD" = 1 ]; then
    rm -f "$(route_watcher_update_hold_file)" 2>/dev/null || true
    UPD_HOLD=0
  fi
  scale_tick_lock_release || true
}

# update_hold_write: hold the watcher's startup wake for the transaction —
# the reload below restarts the agent, and its RunAtLoad start would
# otherwise run the startup wake, starting a stopped VM this update just
# chose to leave dark (route_watcher_update_hold_file for the why). The
# marker carries this pid, so the watcher ignores one left behind by a
# killed update. A failed write is best-effort: the reload still happens.
update_hold_write() {
  local dir f tmp
  if [ "$UPD_HOLD" = 1 ]; then return 0; fi
  dir="$(route_watcher_dir)"
  mkdir -p "$dir" 2>/dev/null || return 0
  f="$(route_watcher_update_hold_file)"
  tmp="$(mktemp "$dir/.update-hold.XXXXXX")" || return 0
  if ! { printf 'pid=%s\n' "$$" >"$tmp" && mv "$tmp" "$f"; }; then
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  UPD_HOLD=1
}

# update_daemons_reload: restart the LaunchAgents that run code out of $ROOT —
# the sleep/wake watcher's Python helper and the webhook receiver — so a
# daemon that predates the swap does not keep executing the old tree while
# the binaries it spawns are new. Only an agent launchd has loaded is
# touched, and a failed reload is a warning, not a failure: the daemon keeps
# the old code until its next restart, and the update itself has already
# been verified by the time this runs after a rollback. The update schedule's
# own agent (com.homefield.update) is never touched: launchd starts it fresh
# per interval, and unloading it could kill the running update.
update_daemons_reload() {
  local label plist
  command -v launchctl >/dev/null 2>&1 || return 0
  for label in com.homefield.route-watcher com.homefield.webhook; do
    case "$label" in
      com.homefield.route-watcher) plist="$(route_watcher_plist_path)" ;;
      com.homefield.webhook) plist="$(webhook_plist_path)" ;;
    esac
    [ -f "$plist" ] || continue
    launchctl list "$label" >/dev/null 2>&1 || continue
    if launch_agent_load "$plist"; then
      log "reloaded the ${label} LaunchAgent"
    else
      hf_print --stderr "homefield: update: could not reload the ${label} LaunchAgent; it keeps the pre-update code until its next restart"
    fi
  done
}

# update_parse_args: parses --check, --allow-minor, --auto, and --schedule.
update_parse_args() {
  UPD_CHECK=0
  UPD_ALLOW_MINOR=0
  UPD_AUTO=0
  UPD_SCHEDULE=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) UPD_CHECK=1; shift ;;
      --allow-minor) UPD_ALLOW_MINOR=1; shift ;;
      --auto) UPD_AUTO=1; shift ;;
      --schedule)
        [ $# -ge 2 ] || die "update: --schedule needs install, remove, or status"
        case "$2" in
          install | remove | status) UPD_SCHEDULE="$2" ;;
          *) die "update: --schedule must be install, remove, or status (got: $2)" ;;
        esac
        shift 2
        ;;
      *) die "update: unknown option $1 (see bin/homefield help)" ;;
    esac
  done
  if [ -n "$UPD_SCHEDULE" ] && { [ "$UPD_CHECK" = 1 ] || [ "$UPD_ALLOW_MINOR" = 1 ] || [ "$UPD_AUTO" = 1 ]; }; then
    die "update: --schedule cannot be combined with --check, --allow-minor, or --auto"
  fi
  if [ "$UPD_AUTO" = 1 ] && [ "$UPD_CHECK" = 1 ]; then
    die "update: --auto cannot be combined with --check"
  fi
}

# update_api <repo> <commits REF|tags>: queries GitHub via curl first, falling
# back to gh api for private repositories.
update_api() {
  local repo="$1" what="$2" ref="${3:-}" out=""
  if command -v curl >/dev/null 2>&1; then
    if out="$(public_api "$repo" "$what" "$ref" 2>/dev/null)" && [ -n "$out" ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  if command -v gh >/dev/null 2>&1; then
    case "$what" in
      commits)
        if out="$(gh api "repos/${repo}/commits/${ref}" --jq '.sha' 2>/dev/null)" && [ -n "$out" ]; then
          printf '%s\n' "$out"
          return 0
        fi
        ;;
      tags)
        if out="$(gh api --paginate "repos/${repo}/tags?per_page=100" --jq '.[].name' 2>/dev/null)" && [ -n "$out" ]; then
          printf '%s\n' "$out"
          return 0
        fi
        ;;
    esac
  fi
  return 1
}

# update_fetch_tarball <repo> <ref> <dest>: downloads the tarball via curl
# first, falling back to gh api for private repositories.
update_fetch_tarball() {
  local repo="$1" ref="$2" dest="$3"
  if command -v curl >/dev/null 2>&1 && curl -fsSL -o "$dest" "https://codeload.github.com/${repo}/tar.gz/${ref}" 2>/dev/null; then
    log "downloaded ${repo} at ${ref}"
    return 0
  fi
  if command -v gh >/dev/null 2>&1 && gh api "repos/${repo}/tarball/${ref}" >"$dest" 2>/dev/null; then
    log "downloaded ${repo} at ${ref} with gh"
    return 0
  fi
  die "update: could not download ${repo} at ${ref} (check network or gh auth)"
}

# update_tarball_commit <tarball> <top_dir>: extracts commit SHA from git
# archive comment or directory suffix, matching install.sh.
update_tarball_commit() {
  local sha=""
  sha="$(gzip -dc "$1" 2>/dev/null | head -c 1024 | grep -a -o 'comment=[0-9a-f]\{40\}' | head -1 | cut -d= -f2)" || true
  if [ -z "$sha" ] && [[ "$2" =~ -([0-9a-f]{7,40})$ ]]; then
    sha="${BASH_REMATCH[1]}"
  fi
  printf '%s' "$sha"
}

# update_read_ref: reads repo, ref, commit from $ROOT/.homefield-ref and
# refuses git checkouts or Homebrew installs.
UPD_REPO="" UPD_REF="" UPD_COMMIT=""
update_read_ref() {
  local key value
  UPD_REPO="" UPD_REF="" UPD_COMMIT=""
  if [ ! -f "$ROOT/.homefield-ref" ]; then
    if [ -e "$ROOT/.git" ] || git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
      die "update: ${ROOT} is a git checkout; update with git pull"
    fi
    die "update: ${ROOT} was not installed by install.sh (no .homefield-ref)"
  fi
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      repo) UPD_REPO="$value" ;;
      ref) UPD_REF="$value" ;;
      commit) UPD_COMMIT="$value" ;;
    esac
  done <"$ROOT/.homefield-ref"
  if [ -z "$UPD_COMMIT" ]; then
    die "update: ${ROOT} was installed by Homebrew; update with brew upgrade homefield"
  fi
  local repo_re='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' ref_re='^[A-Za-z0-9_./-]+$'
  if [[ ! "$UPD_REPO" =~ $repo_re || "$UPD_REPO" == *..* || ! "$UPD_REF" =~ $ref_re || "$UPD_REF" == *..* || "$UPD_REF" == -* ]]; then
    die "update: .homefield-ref has an unusable repo or ref"
  fi
}

# update_resolve: determines UPD_STATUS (up-to-date, fixed, patch, minor,
# minor-blocked, branch) and UPD_TARGET_REF / UPD_LATEST_OVERALL.
UPD_STATUS="" UPD_TARGET_REF="" UPD_TARGET_COMMIT="" UPD_LATEST_OVERALL=""
update_resolve() {
  local repo="$UPD_REPO" ref="$UPD_REF" commit="$UPD_COMMIT" allow_minor="$UPD_ALLOW_MINOR"
  local sha_re='^[0-9a-f]{40}$' tag_re='^v([0-9]+)[.]([0-9]+)[.]([0-9]+)$'
  UPD_STATUS="" UPD_TARGET_REF="" UPD_TARGET_COMMIT="" UPD_LATEST_OVERALL=""

  if [[ "$ref" =~ $sha_re ]]; then
    UPD_STATUS="fixed"
    return 0
  fi

  if [[ "$ref" =~ $tag_re ]]; then
    local cur_a="${BASH_REMATCH[1]}" cur_b="${BASH_REMATCH[2]}" cur_c="${BASH_REMATCH[3]}"
    local tags="" tag="" a b c
    local best_patch="" best_pc="$cur_c"
    local best_all="" la="$cur_a" lb="$cur_b" lc="$cur_c"

    tags="$(update_api "$repo" tags)" || die "update: could not list tags of ${repo}"
    while IFS= read -r tag; do
      [[ "$tag" =~ $tag_re ]] || continue
      a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}"
      if [ "$a" -eq "$cur_a" ] && [ "$b" -eq "$cur_b" ] && [ "$c" -gt "$best_pc" ]; then
        best_patch="$tag"
        best_pc="$c"
      fi
      if [ "$a" -gt "$la" ] || { [ "$a" -eq "$la" ] && { [ "$b" -gt "$lb" ] || { [ "$b" -eq "$lb" ] && [ "$c" -gt "$lc" ]; }; }; }; then
        best_all="$tag"
        la="$a" lb="$b" lc="$c"
      fi
    done <<<"$tags"

    if [ -z "$best_all" ]; then
      UPD_STATUS="up-to-date"
      return 0
    fi
    if [ "$la" -eq "$cur_a" ] && [ "$lb" -eq "$cur_b" ]; then
      UPD_STATUS="patch"
      UPD_TARGET_REF="$best_all"
      return 0
    fi
    UPD_LATEST_OVERALL="$best_all"
    if [ "$allow_minor" = 1 ]; then
      UPD_STATUS="minor"
      UPD_TARGET_REF="$best_all"
    elif [ -n "$best_patch" ]; then
      UPD_STATUS="patch"
      UPD_TARGET_REF="$best_patch"
    else
      UPD_STATUS="minor-blocked"
      UPD_TARGET_REF="$best_all"
    fi
    return 0
  fi

  local current=""
  current="$(update_api "$repo" commits "$ref")" || die "update: could not read ${ref} in ${repo}"
  [[ "$current" =~ $sha_re ]] || die "update: unexpected commit response for ${ref} in ${repo}"
  if [[ "$current" == "$commit"* ]]; then
    UPD_STATUS="up-to-date"
    return 0
  fi
  UPD_STATUS="branch"
  UPD_TARGET_REF="$ref"
  UPD_TARGET_COMMIT="$current"
}

# update_collect_vms: populates UPD_VMS with the VMs to upgrade and verify —
# the Running ones only (#330). A Stopped VM is never started by update:
# waking a scale-to-zero dark or manually stopped VM for a tool update is not
# update's call (its next start, or a demand wake, brings it up; upgrade it
# while it runs). The upgrade loop and the verify loop both iterate
# UPD_VMS, so filtering here covers both. A VM Lima cannot be asked about
# fails the update before anything changes.
UPD_VMS=()
update_collect_vms() {
  UPD_VMS=()
  if [ "$EXPLICIT_INSTANCE" = 1 ]; then
    local st="" rc=0
    st="$(vm_status)" || rc=$?
    [ "$rc" -lt 2 ] || die "update: could not check status of VM ${INSTANCE}"
    [ -n "$st" ] || die "no VM ${INSTANCE}; run bin/homefield install"
    if [ "$st" != "Running" ]; then
      log "update: VM ${INSTANCE} is ${st}; not starting it — upgrade it while it runs (bin/homefield --instance ${INSTANCE} upgrade)"
      return 0
    fi
    UPD_VMS=("$INSTANCE")
    return 0
  fi
  local list="" name vm st rc=0
  if ! list="$(vm_instances)"; then
    if command -v limactl >/dev/null 2>&1; then
      die "update: could not list Lima VMs"
    fi
    return 0
  fi
  local vms=()
  while IFS= read -r name; do
    [ -z "$name" ] || vms+=("$name")
  done <<<"$list"
  for vm in ${vms[@]+"${vms[@]}"}; do
    rc=0
    st="$(vm_status_of "$vm")" || rc=$?
    if [ "$rc" -ge 2 ]; then
      die "update: could not check status of VM ${vm}"
    fi
    if [ -z "$st" ]; then
      # Listed, then gone between the list and the status read: nothing to
      # upgrade, and not a reason to fail the others.
      log "update: VM ${vm} is gone; skipping it"
      continue
    fi
    if [ "$st" != "Running" ]; then
      log "update: VM ${vm} is ${st}; not starting it — upgrade it while it runs"
      continue
    fi
    UPD_VMS+=("$vm")
  done
}

# update_check_idle: fails closed if any target VM is running a job or cannot
# be asked. Returns 10 when UPD_AUTO=1 and a job is running so callers skip.
update_check_idle() {
  local vm st="" rc=0
  for vm in ${UPD_VMS[@]+"${UPD_VMS[@]}"}; do
    INSTANCE="$vm"
    rc=0
    st="$(vm_status)" || rc=$?
    [ "$rc" -lt 2 ] || die "update: could not check status of VM ${vm}"
    if [ "$st" = "Running" ]; then
      if is_job_running; then
        if [ "$UPD_AUTO" = 1 ]; then
          log "auto-update: skipping; a job is running on ${vm}"
          return 10
        fi
        die "update: a job is running on ${vm}; try again when it is idle"
      fi
    fi
  done
}

# update_stage <repo> <ref> <tarball> <stage_dir>: unpacks and validates the
# downloaded tool tree, writing .homefield-ref.
update_stage() {
  local repo="$1" ref="$2" tarball="$3" stage="$4" f top commit
  mkdir -p "$stage"
  tar -xzf "$tarball" -C "$stage" --strip-components=1 || die "update: could not unpack the download"
  for f in bin/homefield vm/lima.yaml vm/provision.sh; do
    [ -f "$stage/$f" ] || die "update: downloaded archive is not homefield ($f is missing)"
  done
  [ -x "$stage/bin/homefield" ] || die "update: bin/homefield in the download is not executable"
  top="$(tar -tzf "$tarball" | sed -n '1s,/.*,,p')"
  commit="$(update_tarball_commit "$tarball" "$top")"
  printf 'repo=%s\nref=%s\ncommit=%s\n' "$repo" "$ref" "$commit" >"$stage/.homefield-ref"
  UPD_TARGET_COMMIT="$commit"
}

# update_rollback <backup_dir> <work_dir>: restores the previous tool copy,
# puts the LaunchAgents back on it, re-provisions every VM the run already
# upgraded to the new commit, and re-verifies every target VM with diagnose.
update_rollback() {
  local backup="$1" work="$2" vm verify_rc=0 restore_rc=0
  log "update: rolling back to ${UPD_REF}${UPD_COMMIT:+ (${UPD_COMMIT:0:7})}"
  if [ -e "$ROOT" ]; then
    mv "$ROOT" "$work/failed" || true
  fi
  mv "$backup" "$ROOT" || die "update: rollback failed: could not restore ${ROOT} from ${backup}"
  UPD_SWAPPED=0
  update_daemons_reload
  # A VM the run already upgraded carries the new commit; the restored tool's
  # upgrade provisions the old one back onto it — the same way the run
  # upgraded it. One that cannot be restored stays on the new commit and is
  # reported, not hidden (#330).
  for vm in ${UPD_UPGRADED[@]+"${UPD_UPGRADED[@]}"}; do
    log "update: restoring VM ${vm} to ${UPD_REF}"
    if ! "${BASH:-bash}" "$ROOT/bin/homefield" ${COLOR_ARG:+"$COLOR_ARG"} --instance "$vm" upgrade </dev/null; then
      hf_print --stderr "homefield: update: could not restore VM ${vm} to ${UPD_REF}; it stays on the newer commit — run bin/homefield --instance ${vm} upgrade when it is idle"
      restore_rc=1
    fi
  done
  for vm in ${UPD_VMS[@]+"${UPD_VMS[@]}"}; do
    if ! "${BASH:-bash}" "$ROOT/bin/homefield" ${COLOR_ARG:+"$COLOR_ARG"} --instance "$vm" diagnose </dev/null; then
      verify_rc=1
    fi
  done
  if [ "$restore_rc" != 0 ]; then
    die "update: rolled back the tool, but at least one already-upgraded VM could not be restored to ${UPD_REF}"
  fi
  if [ "$verify_rc" != 0 ]; then
    die "update: rolled back tool, but post-rollback diagnose failed on at least one VM"
  fi
}

update_now_epoch() {
  local now="${HOMEFIELD_NOW_EPOCH:-}"
  if [ -z "$now" ]; then
    now="$(date +%s)"
  fi
  [[ "$now" =~ ^[0-9]+$ ]] || die "update: HOMEFIELD_NOW_EPOCH must be a non-negative integer"
  printf '%s' "$now"
}

update_interval() {
  local interval="${HOMEFIELD_UPDATE_INTERVAL:-21600}"
  [[ "$interval" =~ ^[0-9]+$ ]] || die "update: HOMEFIELD_UPDATE_INTERVAL must be a non-negative integer (seconds)"
  printf '%s' "$interval"
}

update_auto_mode() {
  local raw="${HOMEFIELD_AUTO_UPDATE:-off}"
  case "$raw" in
    off | 0 | false) printf 'off' ;;
    notify | check) printf 'notify' ;;
    patch | on | 1 | true) printf 'patch' ;;
    *) die "update: unknown HOMEFIELD_AUTO_UPDATE value '${raw}' (expected off, notify, or patch)" ;;
  esac
}

update_state_dir() {
  printf '%s' "${HOMEFIELD_STATE_DIR:-$HOME/.local/state/homefield}"
}

update_read_last_check() {
  local f key value
  f="$(update_state_dir)/update-check.state"
  [ -f "$f" ] || return 0
  while IFS='=' read -r key value || [ -n "$key" ]; do
    if [ "$key" = "last_check" ] && [[ "$value" =~ ^[0-9]+$ ]]; then
      printf '%s' "$value"
      return 0
    fi
  done <"$f"
}

update_write_last_check() {
  local now="$1" dir f tmp
  dir="$(update_state_dir)"
  mkdir -p "$dir"
  f="$dir/update-check.state"
  tmp="$(mktemp "$dir/.update-check.XXXXXX")"
  printf 'last_check=%s\n' "$now" >"$tmp"
  mv "$tmp" "$f"
}

# update_auto_record <now>: marks an auto run's check cycle as complete, so
# the interval gate counts it (#330). A run that ended before its check
# completed — a network failure, or a VM too busy to ask — is never recorded:
# the next tick retries instead of waiting out the whole interval.
update_auto_record() {
  [ "$UPD_AUTO" = 1 ] || return 0
  update_write_last_check "$1"
}

# update_catch_up: upgrade the VMs an earlier update skipped (#379), for an
# --auto run in patch mode that has no new version to install. A VM that is
# behind this tool, running and idle is upgraded; a stopped or busy one is
# marked, and the demand scaler upgrades it when it is next up and idle, before
# it stops it (lib/state.sh, the catch-up mark). Nothing is started, and there
# is no older tool to roll back to: a failed upgrade is reported, and the next
# run tries again. An ephemeral VM is left to its owner: `re-register --watch`
# takes the stopped service of an upgrade for a finished job, and may delete the
# VM under it.
update_catch_up() {
  local list="$INSTANCE" vm st job reg saved="$INSTANCE" rc=0 tries=0 behind=()
  if [ "$EXPLICIT_INSTANCE" != 1 ] && ! list="$(vm_instances)"; then
    log "auto-update: could not list the VMs; not checking whether one is behind"
    return 0
  fi
  while IFS= read -r vm; do
    [ -n "$vm" ] || continue
    INSTANCE="$vm"
    [ "$(state_get ephemeral)" != 1 ] || continue
    if vm_version_behind; then behind+=("$vm"); fi
  done <<<"$list"
  INSTANCE="$saved"
  [ "${#behind[@]}" -gt 0 ] || return 0
  if route_watcher_is_running; then
    log "auto-update: not catching up VMs; the sleep/wake watcher is running"
    return 0
  fi
  # A tick takes seconds, and the next run is hours away: wait for it.
  until scale_tick_lock_acquire; do
    tries=$((tries + 1))
    if [ "$tries" -ge "${HOMEFIELD_SCALE_PRUNE_WAIT:-30}" ]; then
      log "auto-update: not catching up VMs; a fleet watch tick holds the scale lock"
      return 0
    fi
    /bin/sleep 0.5 2>/dev/null || /bin/sleep 1
  done
  trap update_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  for vm in "${behind[@]}"; do
    INSTANCE="$vm"
    st="$(vm_status)" || st=""
    job=0 reg=0
    if [ "$st" = Running ]; then
      GUEST_NO_START=1 registered || reg=$?
      GUEST_NO_START=1 job_running || job=$?
    fi
    # Kept by uninstall --keep-vm: upgrade has nothing to do there.
    [ "$reg" != 1 ] || continue
    if [ -z "$st" ] || [ "$job" -ge 2 ] || [ "$reg" -ge 2 ]; then
      hf_print --stderr "homefield: auto-update: could not ask VM ${vm} whether it is idle; it stays behind for now"
    elif [ "$st" != Running ] || [ "$job" = 0 ]; then
      if catch_up_mark; then
        log "auto-update: VM ${vm} is behind and $([ "$st" = Running ] && echo busy || echo "$st"); it is upgraded when it is next up and idle, or run bin/homefield upgrade --instance ${vm}"
      else
        hf_print --stderr "homefield: auto-update: could not write $(catch_up_file); upgrade VM ${vm} by hand"
        rc=1
      fi
    else
      rm -f "$(catch_up_file)"
      log "auto-update: VM ${vm} is behind; upgrading it"
      if ! "${BASH:-bash}" "$ROOT/bin/homefield" ${COLOR_ARG:+"$COLOR_ARG"} --instance "$vm" upgrade </dev/null; then
        hf_print --stderr "homefield: auto-update: could not upgrade VM ${vm} (log above); the next run tries again"
        rc=1
      fi
    fi
  done
  INSTANCE="$saved"
  update_cleanup
  trap - EXIT INT TERM
  return "$rc"
}

update_plist_path() {
  printf '%s/com.homefield.update.plist' "${HOMEFIELD_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
}

update_schedule() {
  local action="$1" plist dir state_dir interval auto_mode minor_val
  plist="$(update_plist_path)"
  case "$action" in
    install)
      interval="$(update_interval)"
      [ "$interval" -gt 0 ] || die "update: HOMEFIELD_UPDATE_INTERVAL must be > 0 to install a schedule"
      # StartInterval fires can land early (launchd jitter); cmd_update's
      # auto gate tolerates a tenth of the interval, so a jittery fire is not
      # skipped — the two must stay in agreement (see #330).
      if [ -n "${HOMEFIELD_AUTO_UPDATE:-}" ]; then
        auto_mode="$(update_auto_mode)"
      else
        auto_mode="notify"
      fi
      [ "$auto_mode" = patch ] || catch_up_clear_all
      minor_val="${HOMEFIELD_AUTO_UPDATE_MINOR:-0}"
      dir="$(dirname "$plist")"
      state_dir="$(update_state_dir)"
      mkdir -p "$dir" "$state_dir"
      local -a args=("$ROOT/bin/homefield")
      [ "$EXPLICIT_INSTANCE" != 1 ] || args+=(--instance "$INSTANCE")
      args+=(update --auto)
      agent_env_reset
      agent_env_add HOMEFIELD_AUTO_UPDATE "$auto_mode"
      agent_env_add HOMEFIELD_UPDATE_INTERVAL "$interval"
      agent_env_add HOMEFIELD_AUTO_UPDATE_MINOR "$minor_val"
      agent_env_from_shell HOMEFIELD_STATE_DIR LIMA_HOME
      launch_agent_write "$plist" com.homefield.update "$state_dir/update.log" "$interval" "${args[@]}" ||
        die "update: could not write ${plist}"
      command -v launchctl >/dev/null 2>&1 || die "update: launchctl is required to install a macOS schedule"
      launch_agent_load "$plist" || die "update: could not load LaunchAgent ${plist}"
      log "installed update schedule (${plist}, interval=${interval}s, mode=${auto_mode})"
      ;;
    remove)
      catch_up_clear_all
      if [ -f "$plist" ]; then
        launch_agent_unload "$plist"
        rm -f "$plist"
        log "removed update schedule (${plist})"
      else
        log "no update schedule installed"
      fi
      ;;
    status)
      if [ ! -f "$plist" ]; then
        log "update schedule: not installed (${plist})"
        return 0
      fi
      local loaded="no"
      if command -v launchctl >/dev/null 2>&1 && launchctl list com.homefield.update >/dev/null 2>&1; then
        loaded="yes"
      fi
      log "update schedule: installed (${plist}, loaded=${loaded})"
      ;;
  esac
}

cmd_update() {
  # now/last/elapsed/slack serve the --auto gate; declared here so the
  # record calls below can pass "$now" in a manual run too (set -u).
  local auto_mode="" interval="" now="" last="" elapsed=0 slack=0
  update_parse_args "$@"
  if [ -n "$UPD_SCHEDULE" ]; then
    update_schedule "$UPD_SCHEDULE"
    return 0
  fi

  if [ "$UPD_AUTO" = 1 ]; then
    auto_mode="$(update_auto_mode)"
    [ "$auto_mode" = patch ] || catch_up_clear_all
    if [ "$auto_mode" = "off" ]; then
      log "auto-update is disabled (HOMEFIELD_AUTO_UPDATE=off)"
      return 0
    fi
    interval="$(update_interval)"
    if [ "$interval" = 0 ]; then
      log "auto-update schedule is disabled (HOMEFIELD_UPDATE_INTERVAL=0)"
      return 0
    fi
    now="$(update_now_epoch)"
    last="$(update_read_last_check)"
    if [ -n "$last" ] && [ "$now" -ge "$last" ]; then
      elapsed=$((now - last))
      # launchd's StartInterval fires can land early (jitter), so the gate
      # compares against the interval minus a tenth of it: a run a few
      # seconds inside the interval is on schedule, not early — skipping it
      # would skip every other cycle (#330).
      slack=$((interval / 10))
      if [ "$elapsed" -lt $((interval - slack)) ]; then
        log "auto-update: checked recently; next check in $((interval - elapsed))s"
        return 0
      fi
    fi
    # last_check is written when the check cycle completes, not here: a run
    # that finds a busy VM, or fails before it asked anything, must be
    # retried on the next tick, not deferred a full interval (#330).
    if [ "$auto_mode" = "notify" ]; then
      UPD_CHECK=1
    elif [ "${HOMEFIELD_AUTO_UPDATE_MINOR:-0}" = "1" ]; then
      UPD_ALLOW_MINOR=1
    fi
  fi

  update_read_ref
  update_resolve

  case "$UPD_STATUS" in
    fixed)
      log "installed at a fixed commit (${UPD_COMMIT:0:7}), so there is no ref to update"
      update_auto_record "$now"
      [ "$auto_mode" != patch ] || update_catch_up || return 1
      return 0
      ;;
    up-to-date)
      log "homefield is up to date (${UPD_REF}${UPD_COMMIT:+ (${UPD_COMMIT:0:7})})"
      update_auto_record "$now"
      [ "$auto_mode" != patch ] || update_catch_up || return 1
      return 0
      ;;
    minor-blocked)
      log "warning: ${UPD_TARGET_REF} is a minor/major bump from ${UPD_REF} and may include breaking routing-guard changes; read CHANGELOG.md"
      if [ "$UPD_CHECK" = 1 ]; then
        log "pass --allow-minor to apply ${UPD_TARGET_REF}"
        update_auto_record "$now"
        return 0
      fi
      if [ "$UPD_AUTO" = 1 ]; then
        log "auto-update: skipping ${UPD_TARGET_REF} (set HOMEFIELD_AUTO_UPDATE_MINOR=1 to allow minor/major bumps)"
        update_auto_record "$now"
        update_catch_up || return 1
        return 0
      fi
      die "update: refusing minor/major bump ${UPD_TARGET_REF} without --allow-minor"
      ;;
  esac

  if [ -n "$UPD_LATEST_OVERALL" ] && [ "$UPD_STATUS" = "patch" ]; then
    log "note: ${UPD_LATEST_OVERALL} is also available (minor/major bump; pass --allow-minor to apply)"
  fi
  if [ "$UPD_STATUS" = "minor" ]; then
    log "warning: applying minor/major bump ${UPD_TARGET_REF} from ${UPD_REF}; read CHANGELOG.md for any routing-guard changes"
  fi

  if [ "$UPD_CHECK" = 1 ]; then
    if [ "$UPD_STATUS" = "branch" ]; then
      log "update available: ${UPD_REF} moved to ${UPD_TARGET_COMMIT:0:7} (installed: ${UPD_COMMIT:0:7})"
    else
      log "update available: ${UPD_TARGET_REF} (installed: ${UPD_REF})"
    fi
    update_auto_record "$now"
    return 0
  fi

  # The watcher's sleep/wake runs and the demand scaler's tick also stop and
  # start VMs; update must not interleave with either (#330). A live watcher
  # run stands update down outright, and the tick's scale.lock excludes the
  # two: taken for the whole apply and released on every exit path (the trap
  # goes up right after the lock, so a die cannot leak it).
  if route_watcher_is_running; then
    if [ "$UPD_AUTO" = 1 ]; then
      log "auto-update: skipping; the sleep/wake watcher is running"
      return 0
    fi
    die "update: the sleep/wake watcher is running; retry when it is done (bin/homefield route-watch status)"
  fi
  if ! scale_tick_lock_acquire; then
    if [ "$UPD_AUTO" = 1 ]; then
      log "auto-update: skipping; a fleet watch tick holds the scale lock"
      return 0
    fi
    die "update: a fleet watch tick holds the scale lock; retry when it is done"
  fi
  trap update_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  update_collect_vms
  local idle_rc=0
  update_check_idle || idle_rc=$?
  if [ "$idle_rc" = 10 ]; then
    update_cleanup
    UPD_WORK=""
    trap - EXIT INT TERM
    return 0
  elif [ "$idle_rc" != 0 ]; then
    return "$idle_rc"
  fi

  UPD_WORK="$(mktemp -d "$(dirname "$ROOT")/.homefield-update.XXXXXX")"
  update_fetch_tarball "$UPD_REPO" "$UPD_TARGET_REF" "$UPD_WORK/homefield.tar.gz"
  update_stage "$UPD_REPO" "$UPD_TARGET_REF" "$UPD_WORK/homefield.tar.gz" "$UPD_WORK/new"

  # Re-check the watcher and the idle gate right before swapping and stopping
  # any runner: a watcher run, or a job, can have started during the download.
  if route_watcher_is_running; then
    update_cleanup
    UPD_WORK=""
    trap - EXIT INT TERM
    if [ "$UPD_AUTO" = 1 ]; then
      log "auto-update: skipping; the sleep/wake watcher is running"
      return 0
    fi
    die "update: the sleep/wake watcher is running; retry when it is done"
  fi
  idle_rc=0
  update_check_idle || idle_rc=$?
  if [ "$idle_rc" = 10 ]; then
    update_cleanup
    UPD_WORK=""
    trap - EXIT INT TERM
    return 0
  elif [ "$idle_rc" != 0 ]; then
    return "$idle_rc"
  fi

  # The check cycle is complete: the network answered and every VM was asked.
  # Recorded from here, the run counts for the interval gate even if the
  # apply itself fails and rolls back (#330).
  update_auto_record "$now"

  mv "$ROOT" "$UPD_WORK/backup"
  if ! mv "$UPD_WORK/new" "$ROOT"; then
    mv "$UPD_WORK/backup" "$ROOT" || true
    die "update: could not move new copy into ${ROOT}"
  fi
  UPD_SWAPPED=1
  # The daemons run code out of $ROOT; restart the loaded ones so they do not
  # keep the old tree while the binaries they spawn are new. The scale lock
  # is held, so no scaler tick can be mid-flight inside a restarted watcher,
  # and the watcher's startup wake is held for the transaction: the reload's
  # RunAtLoad start would otherwise start a stopped VM this update just chose
  # to leave dark, and flip its routing under the upgrade loop.
  update_hold_write
  update_daemons_reload

  local vm
  for vm in ${UPD_VMS[@]+"${UPD_VMS[@]}"}; do
    log "upgrading VM ${vm}"
    if ! "${BASH:-bash}" "$ROOT/bin/homefield" ${COLOR_ARG:+"$COLOR_ARG"} --instance "$vm" upgrade </dev/null; then
      update_rollback "$UPD_WORK/backup" "$UPD_WORK"
      die "update: upgrade failed on ${vm}; rolled back to ${UPD_REF}"
    fi
    UPD_UPGRADED+=("$vm")
  done

  for vm in ${UPD_VMS[@]+"${UPD_VMS[@]}"}; do
    log "verifying VM ${vm}"
    if ! "${BASH:-bash}" "$ROOT/bin/homefield" ${COLOR_ARG:+"$COLOR_ARG"} --instance "$vm" diagnose </dev/null; then
      update_rollback "$UPD_WORK/backup" "$UPD_WORK"
      die "update: post-update diagnose failed on ${vm}; rolled back to ${UPD_REF}"
    fi
  done

  UPD_SWAPPED=0
  update_cleanup
  UPD_WORK=""
  trap - EXIT INT TERM
  log "updated homefield to ${UPD_TARGET_REF}${UPD_TARGET_COMMIT:+ (${UPD_TARGET_COMMIT:0:7})}"
}
