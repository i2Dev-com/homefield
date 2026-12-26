#!/usr/bin/env bash
# tests/update.sh — homefield update: ref checks, version policy, idle gate,
# apply, verify and rollback.
#
# Run:  bash tests/update.sh
# Exit: 0 when every case passes, 1 otherwise.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$REPO_ROOT/tests/lib.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/homefield-update-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# make_tarball <dest_tar> <top_dir> <upgrade_rc> <diagnose_rc>
make_tarball() {
  local dest="$1" top="$2" up_rc="$3" dg_rc="$4"
  local stage="$TMP/pkg-${top}"
  rm -rf "$stage"
  mkdir -p "$stage/$top/bin" "$stage/$top/vm"
  touch "$stage/$top/vm/lima.yaml" "$stage/$top/vm/provision.sh"
  cat >"$stage/$top/bin/homefield" <<EOF
#!/usr/bin/env bash
printf '%s\n' "NEW_HF:\$*" >>"\${UPD_CALL_LOG:?}"
for a in "\$@"; do
  case "\$a" in
    upgrade) exit ${up_rc} ;;
    diagnose) exit ${dg_rc} ;;
  esac
done
exit 0
EOF
  chmod +x "$stage/$top/bin/homefield"
  # Embed a 40-char commit in the archive name suffix so update_tarball_commit reads it.
  local parent
  parent="$(dirname "$dest")"
  mkdir -p "$parent"
  tar -czf "$dest" -C "$stage" "$top"
}

# setup_env <case_name>: creates an isolated HOME, STUB_BIN, and installed TOOL_ROOT.
setup_env() {
  local name="$1"
  CASE_DIR="$TMP/$name"
  rm -rf "$CASE_DIR"
  mkdir -p "$CASE_DIR/home/.lima/homefield" "$CASE_DIR/stubs" "$CASE_DIR/tool/bin/lib" "$CASE_DIR/tool/vm"
  cp "$REPO_ROOT/bin/homefield" "$CASE_DIR/tool/bin/homefield"
  cp "$REPO_ROOT"/bin/cmd-*.sh "$CASE_DIR/tool/bin/"
  cp "$REPO_ROOT"/bin/lib/*.sh "$CASE_DIR/tool/bin/lib/"
  cp "$REPO_ROOT/vm/lima.yaml" "$CASE_DIR/tool/vm/lima.yaml"
  cp "$REPO_ROOT/vm/provision.sh" "$CASE_DIR/tool/vm/provision.sh"
  printf '# Lima VM for the local GitHub Actions runner.\n' >"$CASE_DIR/home/.lima/homefield/lima.yaml"

  CALL_LOG="$CASE_DIR/calls.log"
  : >"$CALL_LOG"

  cat >"$CASE_DIR/stubs/limactl" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  list)
    printf '%s\n' "${STUB_LIMA_LIST:-homefield Running}"
    exit "${STUB_LIMA_LIST_RC:-0}"
    ;;
  shell)
    case "$*" in *".runner"*)
      [ "${STUB_JOB_RC:-1}" != 2 ] || exit 1
      echo "${STUB_REG:-yes}"
      exit 0 ;;
    esac
    if [ "${STUB_JOB_RC:-1}" = "0" ]; then
      echo "yes"
    elif [ "${STUB_JOB_RC:-1}" = "1" ]; then
      echo "no"
    else
      exit 1
    fi
    exit 0
    ;;
esac
exit 0
EOF
  chmod +x "$CASE_DIR/stubs/limactl"

  cat >"$CASE_DIR/stubs/curl" <<'EOF'
#!/usr/bin/env bash
out=""
url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  *"/tags"*)
    if [ -n "${STUB_TAGS_PAGES:-}" ]; then
      # One page per call, in order: the pages file separates the pages with
      # a form feed, and the counter file proves how many pages were fetched.
      n="$(cat "${UPD_CALL_LOG:?}.tags-page" 2>/dev/null || echo 0)"
      n=$((n + 1))
      printf '%s\n' "$n" >"${UPD_CALL_LOG:?}.tags-page"
      awk -v n="$n" 'BEGIN { RS = "\f" } NR == n' "$STUB_TAGS_PAGES"
      exit "${STUB_CURL_RC:-0}"
    fi
    printf '%s\n' "${STUB_TAGS_JSON:-[]}"
    exit "${STUB_CURL_RC:-0}"
    ;;
  *"/commits/"*)
    printf '%s\n' "${STUB_COMMIT_SHA:-}"
    exit "${STUB_CURL_RC:-0}"
    ;;
  *"codeload.github.com"*"/tar.gz/"*)
    [ -n "${STUB_TARBALL:-}" ] || exit 1
    cp "$STUB_TARBALL" "$out"
    exit 0
    ;;
esac
exit 1
EOF
  chmod +x "$CASE_DIR/stubs/curl"

  cat >"$CASE_DIR/stubs/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$CASE_DIR/stubs/gh"

  cat >"$CASE_DIR/stubs/launchctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "LAUNCHCTL:$*" >>"${UPD_CALL_LOG:?}"
if [ "${1:-}" = "list" ]; then
  exit "${STUB_LAUNCHCTL_LIST_RC:-0}"
fi
exit 0
EOF
  chmod +x "$CASE_DIR/stubs/launchctl"

  # Override old tool's diagnose/upgrade? Real cmd-diagnose needs many lima/gh calls;
  # for rollback verification we wrap cmd_diagnose in a tiny test hook only if STUB_OLD_DG is set.
  if [ "${STUB_OLD_DG:-0}" = "1" ]; then
    cat >"$CASE_DIR/tool/bin/cmd-diagnose.sh" <<'EOF'
#!/usr/bin/env bash
cmd_diagnose() {
  printf '%s\n' "OLD_DIAGNOSE:${INSTANCE:-}:$*" >>"${UPD_CALL_LOG:?}"
  exit "${STUB_OLD_DG_RC:-0}"
}
EOF
  fi
  # The old tool's upgrade is stubbed the same way, so the rollback's
  # re-provision of an already-upgraded VM can be asserted in the call log
  # without running the real upgrade against the stub limactl. --instance is
  # parsed into INSTANCE before the dispatch, so the instance is not in "$@".
  if [ "${STUB_OLD_UP:-0}" = "1" ]; then
    cat >"$CASE_DIR/tool/bin/cmd-install.sh" <<'EOF'
#!/usr/bin/env bash
cmd_upgrade() {
  printf '%s\n' "OLD_UPGRADE:${INSTANCE:-}:$*" >>"${UPD_CALL_LOG:?}"
  exit "${STUB_OLD_UP_RC:-0}"
}
EOF
  fi
}

run_update() {
  env -i \
    HOME="$CASE_DIR/home" \
    PATH="$CASE_DIR/stubs:$PATH" \
    UPD_CALL_LOG="$CALL_LOG" \
    HOMEFIELD_STATE_DIR="$CASE_DIR/state" \
    HOMEFIELD_LAUNCH_AGENTS_DIR="$CASE_DIR/launch_agents" \
    HOMEFIELD_AUTO_UPDATE="${HOMEFIELD_AUTO_UPDATE:-}" \
    HOMEFIELD_UPDATE_INTERVAL="${HOMEFIELD_UPDATE_INTERVAL:-}" \
    HOMEFIELD_AUTO_UPDATE_MINOR="${HOMEFIELD_AUTO_UPDATE_MINOR:-}" \
    HOMEFIELD_NOW_EPOCH="${HOMEFIELD_NOW_EPOCH:-}" \
    UPDATE_HOLD_FILE="${UPDATE_HOLD_FILE:-}" \
    STUB_TAGS_JSON="${STUB_TAGS_JSON:-}" \
    STUB_TAGS_PAGES="${STUB_TAGS_PAGES:-}" \
    STUB_COMMIT_SHA="${STUB_COMMIT_SHA:-}" \
    STUB_CURL_RC="${STUB_CURL_RC:-0}" \
    STUB_TARBALL="${STUB_TARBALL:-}" \
    STUB_LIMA_LIST="${STUB_LIMA_LIST:-homefield Running}" \
    STUB_LIMA_LIST_RC="${STUB_LIMA_LIST_RC:-0}" \
    STUB_JOB_RC="${STUB_JOB_RC:-1}" \
    STUB_REG="${STUB_REG:-}" \
    STUB_OLD_DG_RC="${STUB_OLD_DG_RC:-0}" \
    STUB_OLD_UP_RC="${STUB_OLD_UP_RC:-0}" \
    STUB_LAUNCHCTL_LIST_RC="${STUB_LAUNCHCTL_LIST_RC:-0}" \
    bash "$CASE_DIR/tool/bin/homefield" update "$@" 2>&1 </dev/null
}

AAA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
BBB="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# 1. Refuses git checkout (no .homefield-ref)
setup_env git_checkout
mkdir -p "$CASE_DIR/tool/.git"
out="$(run_update)"; rc=$?
record "git checkout: refused with git pull hint" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "git pull")"

# 2. Refuses Homebrew install (empty commit in .homefield-ref)
setup_env brew_install
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=\n' >"$CASE_DIR/tool/.homefield-ref"
out="$(run_update)"; rc=$?
record "homebrew install: refused with brew upgrade hint" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "brew upgrade homefield")"

# 3. --check when up to date
setup_env check_uptodate
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.3"\n  },\n  {\n    "name": "v0.5.2"\n  }\n]'
out="$(run_update --check)"; rc=$?
record "--check up-to-date: exits 0 and reports up to date" "0/yes" "$rc/$(has "$out" "up to date (v0.5.3")"

# 4. --check with minor bump only (does not fail, mentions --allow-minor)
setup_env check_minor
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
out="$(run_update --check)"; rc=$?
record "--check minor available: exits 0 and mentions --allow-minor" "0/yes" "$rc/$(has "$out" "--allow-minor")"

# 4b. A tag list longer than one page (100 a page): the newest tag sits on
# page 2, and a check that reads only page 1 would call the tool up to date.
setup_env check_tags_page2
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
pages="$CASE_DIR/tags-pages"
{
  printf '[\n'
  i=1
  while [ "$i" -le 100 ]; do
    printf '  {\n    "name": "v0.4.%s"\n  }' "$i"
    [ "$i" -lt 100 ] && printf ','
    printf '\n'
    i=$((i + 1))
  done
  printf ']\n'
  printf '\f[\n  {\n    "name": "v9.9.9"\n  }\n]\n'
} >"$pages"
STUB_TAGS_PAGES="$pages"
out="$(run_update --check)"; rc=$?
record "--check with a second tag page: the newest tag is found" "0/yes" \
  "$rc/$(has "$out" "pass --allow-minor to apply v9.9.9")"
record "...and the second page was fetched" "2" "$(cat "$CASE_DIR/calls.log.tags-page")"
unset STUB_TAGS_PAGES

# 5. Refuses minor bump without --allow-minor
setup_env refuse_minor
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
out="$(run_update)"; rc=$?
record "minor bump without --allow-minor: refused" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "refusing minor/major bump v0.6.0")"

# 6. Idle gate: refuses when a job is running, without modifying .homefield-ref
setup_env busy_vm
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=0
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "busy VM: refused and .homefield-ref untouched" "nonzero/yes/yes" "$(nonzero "$rc")/$(has "$out" "a job is running")/$(has "$ref_after" "ref=v0.5.3")"

# 7. Idle gate: fails closed when job state is unknown
setup_env unknown_job
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=2
out="$(run_update)"; rc=$?
record "unknown job state: fails closed" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "could not ask VM")"

# 8. Patch bump applies cleanly, updates .homefield-ref, runs upgrade + diagnose
setup_env patch_apply
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
TAR_OK="$TMP/patch-ok.tar.gz"
make_tarball "$TAR_OK" "homefield-${BBB}" 0 0
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "patch bump: exits 0 and notes minor" "0/yes/yes" "$rc/$(has "$out" "updated homefield to v0.5.4")/$(has "$out" "v0.6.0 is also available")"
record "patch bump: .homefield-ref updated and upgrade+diagnose ran" "yes/yes/yes" "$(has "$ref_after" "ref=v0.5.4")/$(has "$calls" "NEW_HF:--instance homefield upgrade")/$(has "$calls" "NEW_HF:--instance homefield diagnose")"

# 9. --allow-minor applies minor bump with warning
setup_env minor_apply
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(run_update --allow-minor)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "--allow-minor: exits 0 and updates to v0.6.0" "0/yes/yes" "$rc/$(has "$out" "warning: applying minor/major bump v0.6.0")/$(has "$ref_after" "ref=v0.6.0")"

# 10. Rollback when upgrade fails
STUB_OLD_DG=1 setup_env rollback_upgrade
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
TAR_FAIL_UP="$TMP/fail-up.tar.gz"
make_tarball "$TAR_FAIL_UP" "homefield-${BBB}" 1 0
STUB_TARBALL="$TAR_FAIL_UP"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "rollback on upgrade failure: nonzero, restored .homefield-ref, re-ran diagnose" "nonzero/yes/yes/yes" "$(nonzero "$rc")/$(has "$out" "rolled back to v0.5.3")/$(has "$ref_after" "ref=v0.5.3")/$(has "$calls" "OLD_DIAGNOSE:")"

# 11. Rollback when post-update diagnose fails
STUB_OLD_UP=1 STUB_OLD_DG=1 setup_env rollback_diagnose
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
TAR_FAIL_DG="$TMP/fail-dg.tar.gz"
make_tarball "$TAR_FAIL_DG" "homefield-${BBB}" 0 1
STUB_TARBALL="$TAR_FAIL_DG"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "rollback on diagnose failure: nonzero, restored .homefield-ref, re-ran diagnose" "nonzero/yes/yes/yes" "$(nonzero "$rc")/$(has "$out" "post-update diagnose failed")/$(has "$ref_after" "ref=v0.5.3")/$(has "$calls" "OLD_DIAGNOSE:")"

# 12. Interrupted update (SIGTERM during upgrade) restores backup
setup_env sigterm_rollback
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
TAR_TERM="$TMP/term.tar.gz"
term_stage="$TMP/pkg-term"
rm -rf "$term_stage"
mkdir -p "$term_stage/homefield-${BBB}/bin" "$term_stage/homefield-${BBB}/vm"
touch "$term_stage/homefield-${BBB}/vm/lima.yaml" "$term_stage/homefield-${BBB}/vm/provision.sh"
cat >"$term_stage/homefield-${BBB}/bin/homefield" <<'EOF'
#!/usr/bin/env bash
kill -TERM "$PPID"
sleep 5
EOF
chmod +x "$term_stage/homefield-${BBB}/bin/homefield"
tar -czf "$TAR_TERM" -C "$term_stage" "homefield-${BBB}"
STUB_TARBALL="$TAR_TERM"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "interrupted update (SIGTERM): restores backup .homefield-ref" "nonzero/yes/yes" "$(nonzero "$rc")/$(has "$out" "update interrupted; restoring previous copy")/$(has "$ref_after" "ref=v0.5.3")"

# 13. --auto with HOMEFIELD_AUTO_UPDATE=off (default)
setup_env auto_off
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
out="$(HOMEFIELD_AUTO_UPDATE=off HOMEFIELD_NOW_EPOCH=1000 run_update --auto)"; rc=$?
record "--auto off: exits 0 without creating state file" "0/yes/no" "$rc/$(has "$out" "auto-update is disabled")/$([ -f "$CASE_DIR/state/update-check.state" ] && echo yes || echo no)"

# 14. --auto notify mode + interval gating
setup_env auto_notify
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=10000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "--auto notify: exits 0, reports update, does not modify tool" "0/yes/yes" "$rc/$(has "$out" "update available: v0.5.4")/$(has "$ref_after" "ref=v0.5.3")"
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=11000 run_update --auto)"; rc=$?
record "--auto interval gate: skips within interval" "0/yes" "$rc/$(has "$out" "checked recently")"
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=14000 run_update --auto)"; rc=$?
record "--auto interval gate: checks again after interval" "0/yes" "$rc/$(has "$out" "update available: v0.5.4")"

# 15. --auto patch mode skips cleanly (exit 0) when VM is busy
setup_env auto_busy
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=0
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=20000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "--auto patch busy VM: skips with exit 0 and leaves .homefield-ref untouched" "0/yes/yes" "$rc/$(has "$out" "auto-update: skipping; a job is running")/$(has "$ref_after" "ref=v0.5.3")"

# 16. --auto patch mode skips minor bump cleanly without HOMEFIELD_AUTO_UPDATE_MINOR=1
STUB_OLD_UP=1 setup_env auto_minor_skip
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=20000 run_update --auto)"; rc=$?
record "--auto patch minor-only: skips with exit 0" "0/yes" "$rc/$(has "$out" "auto-update: skipping v0.6.0")"

# 17. --auto patch mode applies patch bump when idle
setup_env auto_patch_apply
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=20000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "--auto patch idle VM: applies v0.5.4" "0/yes/yes" "$rc/$(has "$out" "updated homefield to v0.5.4")/$(has "$ref_after" "ref=v0.5.4")"

# 18. --schedule install, status, remove
setup_env schedule_cmd
out="$(HOMEFIELD_UPDATE_INTERVAL=7200 run_update --schedule install)"; rc=$?
plist="$CASE_DIR/launch_agents/com.homefield.update.plist"
plist_body="$(cat "$plist")"
calls="$(cat "$CALL_LOG")"
record "--schedule install: writes plist and loads via launchctl" "0/yes/yes/yes/yes" "$rc/$(has "$out" "installed update schedule")/$(has "$plist_body" "<integer>7200</integer>")/$(has "$plist_body" "<string>notify</string>")/$(has "$calls" "LAUNCHCTL:load -w")"
out="$(run_update --schedule status)"; rc=$?
record "--schedule status: reports installed and loaded=yes" "0/yes" "$rc/$(has "$out" "installed (${plist}, loaded=yes)")"
out="$(run_update --schedule remove)"; rc=$?
record "--schedule remove: unloads and deletes plist" "0/yes/no" "$rc/$(has "$out" "removed update schedule")/$([ -f "$plist" ] && echo yes || echo no)"

# 19. --schedule install preserves --instance, HOMEFIELD_STATE_DIR, and LIMA_HOME (with XML escaping)
setup_env schedule_overrides
out="$(env -i HOME="$CASE_DIR/home" PATH="$CASE_DIR/stubs:$PATH" UPD_CALL_LOG="$CALL_LOG" HOMEFIELD_STATE_DIR="$CASE_DIR/custom_state" HOMEFIELD_LAUNCH_AGENTS_DIR="$CASE_DIR/launch_agents" LIMA_HOME="$CASE_DIR/lima<1>&2" bash "$CASE_DIR/tool/bin/homefield" --instance runner-2 update --schedule install 2>&1 </dev/null)"; rc=$?
plist="$CASE_DIR/launch_agents/com.homefield.update.plist"
plist_body="$(cat "$plist")"
record "--schedule install with overrides: preserves --instance, STATE_DIR, and escaped LIMA_HOME" "0/yes/yes/yes/yes" "$rc/$(has "$plist_body" "<string>--instance</string>")/$(has "$plist_body" "<string>runner-2</string>")/$(has "$plist_body" "<string>${CASE_DIR}/custom_state</string>")/$(has "$plist_body" "<string>${CASE_DIR}/lima&lt;1&gt;&amp;2</string>")"

# 20. Stopped VM (fleet): not started, not upgraded; the tool itself still updates
setup_env stopped_vm
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_LIMA_LIST="homefield Stopped"
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "stopped VM: skipped without starting it, tool still updates" "0/yes/yes/yes/no" "$rc/$(has "$out" "not starting it")/$(has "$out" "updated homefield to v0.5.4")/$(has "$ref_after" "ref=v0.5.4")/$(has "$calls" "NEW_HF:--instance homefield upgrade")"

# 21. Explicit --instance on a Stopped VM: nothing is started, exit 0
setup_env stopped_explicit
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_LIMA_LIST="homefield Stopped"
STUB_JOB_RC=1
out="$(env -i HOME="$CASE_DIR/home" PATH="$CASE_DIR/stubs:$PATH" UPD_CALL_LOG="$CALL_LOG" HOMEFIELD_STATE_DIR="$CASE_DIR/state" HOMEFIELD_LAUNCH_AGENTS_DIR="$CASE_DIR/launch_agents" STUB_TARBALL="$TAR_OK" STUB_LIMA_LIST="homefield Stopped" STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]' bash "$CASE_DIR/tool/bin/homefield" --instance homefield update 2>&1 </dev/null)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "explicit --instance on a stopped VM: exit 0, not started, tool updates" "0/yes/yes/no/yes" "$rc/$(has "$out" "not starting it")/$(has "$ref_after" "ref=v0.5.4")/$(has "$calls" "NEW_HF:--instance homefield upgrade")/$(has "$out" "updated homefield to v0.5.4")"

# 22. Rollback re-provisions the VMs the run already upgraded (#330)
STUB_OLD_UP=1 STUB_OLD_DG=1 setup_env rollback_partial
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
mkdir -p "$CASE_DIR/home/.lima/second"
printf '# Lima VM for the local GitHub Actions runner.\n' >"$CASE_DIR/home/.lima/second/lima.yaml"
TAR_PART="$TMP/part.tar.gz"
part_stage="$TMP/pkg-part"
rm -rf "$part_stage"
mkdir -p "$part_stage/homefield-${BBB}/bin" "$part_stage/homefield-${BBB}/vm"
touch "$part_stage/homefield-${BBB}/vm/lima.yaml" "$part_stage/homefield-${BBB}/vm/provision.sh"
cat >"$part_stage/homefield-${BBB}/bin/homefield" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "NEW_HF:$*" >>"${UPD_CALL_LOG:?}"
case "$*" in
  *"--instance second upgrade"*) exit 1 ;;
esac
exit 0
EOF
chmod +x "$part_stage/homefield-${BBB}/bin/homefield"
tar -czf "$TAR_PART" -C "$part_stage" "homefield-${BBB}"
STUB_TARBALL="$TAR_PART"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_LIMA_LIST=$'homefield Running\nsecond Running'
STUB_JOB_RC=1
out="$(run_update)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
calls="$(cat "$CALL_LOG")"
record "partial upgrade failure: rolls back and re-provisions the already-upgraded VM" "nonzero/yes/yes/yes/yes" "$(nonzero "$rc")/$(has "$out" "rolled back to v0.5.3")/$(has "$ref_after" "ref=v0.5.3")/$(has "$calls" "OLD_UPGRADE:homefield:")/$(has "$calls" "NEW_HF:--instance homefield upgrade")"
record "partial upgrade failure: the second VM's failed upgrade is not re-run, both are diagnosed" "yes/no/yes/yes" "$(has "$calls" "NEW_HF:--instance second upgrade")/$(has "$calls" "OLD_UPGRADE:second:")/$(has "$calls" "OLD_DIAGNOSE:homefield:")/$(has "$calls" "OLD_DIAGNOSE:second:")"
record "partial upgrade failure: the scale lock is released on the die path" "no" "$([ -d "$CASE_DIR/state/route-watcher/scale.lock" ] && echo yes || echo no)"

# 23. A live sleep/wake watcher run stands update down (#330)
setup_env watcher_running
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
mkdir -p "$CASE_DIR/state/route-watcher"
printf 'pid=%s\nstarted=%s\n' "$$" "$(date +%s)" >"$CASE_DIR/state/route-watcher/running"
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=30000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "watcher running: auto skips with exit 0 and leaves the tool untouched" "0/yes/yes" "$rc/$(has "$out" "auto-update: skipping; the sleep/wake watcher is running")/$(has "$ref_after" "ref=v0.5.3")"
out="$(run_update)"; rc=$?
record "watcher running: a manual update refuses with a nonzero exit" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "the sleep/wake watcher is running")"

# 24. A fleet watch tick holding the scale lock stands update down (#330)
setup_env scale_lock_held
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_JOB_RC=1
mkdir -p "$CASE_DIR/state/route-watcher/scale.lock"
# The lock owner is a process whose command line is the tick's — the
# acquire checks the command line, not just the pid, so this suite's own
# shell would be read as a recycled pid and the lock stolen.
bash -c "exec -a '$REPO_ROOT/bin/homefield fleet watch --max-ticks 1' sleep 30" &
LOCKPID=$!
printf '%s\n' "$LOCKPID" >"$CASE_DIR/state/route-watcher/scale.lock/pid"
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=31000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "scale lock held: auto skips with exit 0 and leaves the tool untouched" "0/yes/yes" "$rc/$(has "$out" "auto-update: skipping; a fleet watch tick holds the scale lock")/$(has "$ref_after" "ref=v0.5.3")"
out="$(run_update)"; rc=$?
record "scale lock held: a manual update refuses with a nonzero exit" "nonzero/yes" "$(nonzero "$rc")/$(has "$out" "a fleet watch tick holds the scale lock")"
kill "$LOCKPID" 2>/dev/null || :
wait "$LOCKPID" 2>/dev/null || :

# 25. Loaded daemon LaunchAgents are reloaded after the swap (#330), under the
# watcher's startup-wake hold
setup_env daemon_reload
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
TAR_HOLD="$TMP/hold.tar.gz"
hold_stage="$TMP/pkg-hold"
rm -rf "$hold_stage"
mkdir -p "$hold_stage/homefield-${BBB}/bin" "$hold_stage/homefield-${BBB}/vm"
touch "$hold_stage/homefield-${BBB}/vm/lima.yaml" "$hold_stage/homefield-${BBB}/vm/provision.sh"
cat >"$hold_stage/homefield-${BBB}/bin/homefield" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "NEW_HF:$*" >>"${UPD_CALL_LOG:?}"
if [ -f "${UPDATE_HOLD_FILE:-}" ]; then
  printf '%s\n' "HOLD:present" >>"${UPD_CALL_LOG:?}"
fi
exit 0
EOF
chmod +x "$hold_stage/homefield-${BBB}/bin/homefield"
tar -czf "$TAR_HOLD" -C "$hold_stage" "homefield-${BBB}"
STUB_TARBALL="$TAR_HOLD"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=1
mkdir -p "$CASE_DIR/launch_agents"
: >"$CASE_DIR/launch_agents/com.homefield.route-watcher.plist"
: >"$CASE_DIR/launch_agents/com.homefield.webhook.plist"
UPDATE_HOLD_FILE="$CASE_DIR/state/route-watcher/update-hold"
out="$(run_update)"; rc=$?
calls="$(cat "$CALL_LOG")"
rw_plist="$CASE_DIR/launch_agents/com.homefield.route-watcher.plist"
wh_plist="$CASE_DIR/launch_agents/com.homefield.webhook.plist"
record "loaded daemon agents are unloaded and reloaded after the swap" "0/yes/yes/yes/yes" "$rc/$(has "$calls" "LAUNCHCTL:unload -w ${rw_plist}")/$(has "$calls" "LAUNCHCTL:load -w ${rw_plist}")/$(has "$calls" "LAUNCHCTL:unload -w ${wh_plist}")/$(has "$calls" "LAUNCHCTL:load -w ${wh_plist}")"
record "the startup-wake hold is present during the transaction and gone after it" "yes/no" "$(has "$calls" "HOLD:present")/$([ -f "$UPDATE_HOLD_FILE" ] && echo yes || echo no)"
record "a successful update releases the scale lock" "no" "$([ -d "$CASE_DIR/state/route-watcher/scale.lock" ] && echo yes || echo no)"

# 26. --auto: a busy skip is not recorded, so the next tick retries within the interval (#330)
setup_env auto_busy_retries
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TARBALL="$TAR_OK"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
STUB_JOB_RC=0
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=40000 run_update --auto)"; rc=$?
record "auto busy: skips with exit 0 and records no last_check" "0/yes/no" "$rc/$(has "$out" "auto-update: skipping; a job is running")/$([ -f "$CASE_DIR/state/update-check.state" ] && echo yes || echo no)"
STUB_JOB_RC=1
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=46000 run_update --auto)"; rc=$?
ref_after="$(cat "$CASE_DIR/tool/.homefield-ref")"
record "auto busy: the next tick inside the interval applies the update" "0/yes/yes" "$rc/$(has "$out" "updated homefield to v0.5.4")/$(has "$ref_after" "ref=v0.5.4")"

# 27. --auto: a fire slightly inside the interval still checks (launchd jitter, #330)
setup_env auto_jitter
printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.4"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=50000 run_update --auto)"; rc=$?
record "auto jitter: the first run checks and reports" "0/yes" "$rc/$(has "$out" "update available: v0.5.4")"
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=53599 run_update --auto)"; rc=$?
record "auto jitter: a run 1s inside the interval still checks" "0/yes" "$rc/$(has "$out" "update available: v0.5.4")"
out="$(HOMEFIELD_AUTO_UPDATE=notify HOMEFIELD_UPDATE_INTERVAL=3600 HOMEFIELD_NOW_EPOCH=55000 run_update --auto)"; rc=$?
record "auto jitter: a run well inside the interval still skips" "0/yes" "$rc/$(has "$out" "checked recently")"

# 27b. --auto catches up the VMs an earlier update skipped (#379): patch mode
# only, nothing started, and no record of a version means behind.
# catch_up_case <name> <vm rows>: up to date at v0.5.3, both VMs known to Lima.
catch_up_case() {
  STUB_OLD_UP=1 setup_env "$1"
  mkdir -p "$CASE_DIR/home/.lima/second" "$CASE_DIR/state"
  cp "$CASE_DIR/home/.lima/homefield/lima.yaml" "$CASE_DIR/home/.lima/second/lima.yaml"
  printf 'repo=i2Dev-com/homefield\nref=v0.5.3\ncommit=%s\n' "$AAA" >"$CASE_DIR/tool/.homefield-ref"
  STUB_LIMA_LIST="$2" STUB_JOB_RC=1 STUB_OLD_UP_RC=0
  STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.5.3"\n  }\n]'
}
at() { printf 'tool_version=%s\n' "$2" >"$CASE_DIR/state/$1.state"; }
auto() { out="$(HOMEFIELD_AUTO_UPDATE="${1:-patch}" HOMEFIELD_NOW_EPOCH="${2:-20000}" run_update --auto)"; rc=$?; }
upgraded() { grep -c "^OLD_UPGRADE:$1:" "$CALL_LOG" || true; }
marked() { cat "$CASE_DIR/state/$1.catch-up" 2>/dev/null || echo none; }
both=$'homefield Running\nsecond Stopped'

catch_up_case catch_up "$both"; auto
record "--auto up to date: the running VM without a record is upgraded, the stopped one only marked" "0/1/0/v0.5.3 $AAA/none" \
  "$rc/$(upgraded homefield)/$(upgraded second)/$(marked second)/$(marked homefield)"
record "...and the scale lock is let go" "no" "$([ -e "$CASE_DIR/state/route-watcher/scale.lock" ] && echo yes || echo no)"
at homefield "v0.5.3 $AAA"; at second "v0.5.3 ${AAA:0:7}"; rm -f "$CASE_DIR/state/"*.catch-up; : >"$CALL_LOG"; auto patch 90000
record "...VMs at this version are left alone, a short commit included" "0/0/none" "$rc/$(upgraded '.*')/$(marked second)"
at homefield "v0.5.2 $BBB"; : >"$CALL_LOG"; auto patch 180000
record "...one at an older version is upgraded" "0/1" "$rc/$(upgraded homefield)"

catch_up_case catch_up_busy "homefield Running"; STUB_JOB_RC=0; auto
record "--auto: a busy VM that is behind is marked, not upgraded" "0/0/v0.5.3 $AAA" "$rc/$(upgraded homefield)/$(marked homefield)"
catch_up_case catch_up_unknown "homefield Running"; STUB_JOB_RC=2; auto
record "...one that cannot be asked is reported and left alone" "0/0/none/yes" \
  "$rc/$(upgraded homefield)/$(marked homefield)/$(has "$out" 'could not ask VM homefield')"

catch_up_case catch_up_ephemeral "$both"
echo 'ephemeral=1' >"$CASE_DIR/state/homefield.state"; echo 'ephemeral=1' >"$CASE_DIR/state/second.state"; auto
record "...an ephemeral one is neither upgraded nor marked" "0/0/none" "$rc/$(upgraded '.*')/$(marked second)"
catch_up_case catch_up_unregistered "homefield Running"; STUB_REG=no auto
record "...one without a runner (uninstall --keep-vm) is passed over, and the run succeeds" "0/0/none" \
  "$rc/$(upgraded homefield)/$(marked homefield)"

catch_up_case catch_up_minor "$both"
STUB_TAGS_JSON=$'[\n  {\n    "name": "v0.6.0"\n  },\n  {\n    "name": "v0.5.3"\n  }\n]'; auto
record "--auto with only a minor release out: still catches up" "0/1/v0.5.3 $AAA" "$rc/$(upgraded homefield)/$(marked second)"

catch_up_case catch_up_fail $'homefield Running\nsecond Running'; STUB_OLD_UP_RC=1; auto
record "--auto: a failed catch-up is reported, the next VM still tried, the tool left alone" "nonzero/1/1/yes/yes" \
  "$(nonzero "$rc")/$(upgraded homefield)/$(upgraded second)/$(has "$out" 'could not upgrade VM homefield')/$(has "$(cat "$CASE_DIR/tool/.homefield-ref")" 'ref=v0.5.3')"

catch_up_case catch_up_notify "$both"; echo "v0.5.3 $AAA" >"$CASE_DIR/state/second.catch-up"; auto notify
record "--auto notify: upgrades nothing and drops a mark left by patch mode" "0/0/none" "$rc/$(upgraded '.*')/$(marked second)"
echo "v0.5.3 $AAA" >"$CASE_DIR/state/second.catch-up"; run_update --schedule remove >/dev/null
record "--schedule remove: drops it too" "none" "$(marked second)"
out="$(run_update)"; rc=$?
record "a manual update that is up to date: upgrades nothing" "0/0/none" "$rc/$(upgraded '.*')/$(marked second)"

catch_up_case catch_up_instance "$both"
out="$(HOMEFIELD_AUTO_UPDATE=patch HOMEFIELD_NOW_EPOCH=20000 run_update --instance second --auto)"; rc=$?
record "--auto for one instance: only that VM is looked at" "0/0/v0.5.3 $AAA" "$rc/$(upgraded homefield)/$(marked second)"
STUB_LIMA_LIST="" STUB_OLD_UP_RC=""

# 28. The watcher's startup wake stands down while an update holds the marker
# (#330). route-watcher.py is macOS-only (IOKit at import); elsewhere the
# suite skips this part, the way tests/webhook.sh does.
if HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "
import importlib.util
spec = importlib.util.spec_from_file_location('rw', '$ROOT/bin/route-watcher.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
" 2>/dev/null; then
  hold_file="$TMP/state/route-watcher/update-hold"
  mkdir -p "$TMP/state/route-watcher"
  hold_py='
import importlib.util, sys
spec = importlib.util.spec_from_file_location("rw", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
print("yes" if m.update_hold_active() else "no")
'
  # A live pid whose command line is an update holds the wake.
  ( exec -a "$CASE_DIR/tool/bin/homefield --instance fake update" sleep 30 ) 2>/dev/null &
  hold_pid=$!
  printf 'pid=%s\n' "$hold_pid" >"$hold_file"
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "$hold_py" "$ROOT/bin/route-watcher.py")"
  record "watcher: a hold naming a live update pid is active" "yes" "$r"
  kill "$hold_pid" 2>/dev/null || true
  wait "$hold_pid" 2>/dev/null
  # A dead pid does not hold it: a killed update cannot suppress the next
  # startup wake for good.
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "$hold_py" "$ROOT/bin/route-watcher.py")"
  record "watcher: a hold naming a dead pid is ignored" "no" "$r"
  # A live pid that is not an update does not hold it either (a recycled pid).
  python3 -c 'import time; time.sleep(30)' 2>/dev/null &
  innocent_pid=$!
  printf 'pid=%s\n' "$innocent_pid" >"$hold_file"
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "$hold_py" "$ROOT/bin/route-watcher.py")"
  record "watcher: a hold naming a live non-update pid is ignored" "no" "$r"
  kill "$innocent_pid" 2>/dev/null || true
  wait "$innocent_pid" 2>/dev/null
  rm -f "$hold_file"
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "$hold_py" "$ROOT/bin/route-watcher.py")"
  record "watcher: no hold file is not active" "no" "$r"
  # The startup wake is deferred, not dropped: it runs once the hold clears,
  # whenever the watcher happened to start — a hold removed before the agent
  # reached the check cannot be missed. The marker is cleared two seconds in,
  # while the watcher's poll loop is waiting.
  ( exec -a "$CASE_DIR/tool/bin/homefield --instance fake update" sleep 30 ) 2>/dev/null &
  hold_pid=$!
  printf 'pid=%s\n' "$hold_pid" >"$hold_file"
  ( sleep 2; rm -f "$hold_file" ) &
  rm_job=$!
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "
import importlib.util, sys, threading, time
spec = importlib.util.spec_from_file_location('rw', sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
ran = []
m.start_wake = lambda: ran.append(1)
t = threading.Thread(target=m._deferred_startup_wake, daemon=True)
t.start()
time.sleep(1.5)
held = list(ran)
t.join(timeout=15)
print('%s/%s' % ('yes' if not held else 'no', 'yes' if ran else 'no'))
" "$ROOT/bin/route-watcher.py")"
  kill "$hold_pid" 2>/dev/null || true
  wait "$hold_pid" 2>/dev/null
  wait "$rm_job" 2>/dev/null || true
  record "watcher: the deferred startup wake waits out the hold and runs after it clears" "yes/yes" "$r"
  # The sleep side cancels the deferred wake before its flip (cancel, join,
  # then stop_wake and flip, the way on_power_event does it), so a wake the
  # reload deferred cannot fire into the flip and route repositories back
  # to local after the sleep side moved them to hosted.
  ( exec -a "$CASE_DIR/tool/bin/homefield --instance fake update" sleep 30 ) 2>/dev/null &
  hold_pid=$!
  printf 'pid=%s\n' "$hold_pid" >"$hold_file"
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "
import importlib.util, sys, threading, time
spec = importlib.util.spec_from_file_location('rw', sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
ran = []
m.start_wake = lambda: ran.append(1)
t = threading.Thread(target=m._deferred_startup_wake, daemon=True)
t.start()
time.sleep(0.3)
m.deferred_wake_cancel.set()
t.join(timeout=5)
print('%s/%s' % ('no' if not ran else 'YES', 'yes' if not t.is_alive() else 'no'))
" "$ROOT/bin/route-watcher.py")"
  record "watcher: the sleep notification cancels the deferred wake before its flip" "no/yes" "$r"
  # A sleep flip already running when the hold clears drops it too: the
  # wake side restores what is pending when the Mac is back.
  r="$(HOMEFIELD_STATE_DIR="$TMP/state" python3 -c "
import importlib.util, sys, threading, time, os
spec = importlib.util.spec_from_file_location('rw', sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
ran = []
m.start_wake = lambda: ran.append(1)
t = threading.Thread(target=m._deferred_startup_wake, daemon=True)
t.start()
time.sleep(0.3)
m.scale_gate.clear()
os.remove(m.UPDATE_HOLD_FILE)
t.join(timeout=5)
print('%s/%s' % ('no' if not ran else 'YES', 'yes' if not t.is_alive() else 'no'))
" "$ROOT/bin/route-watcher.py")"
  kill "$hold_pid" 2>/dev/null || true
  wait "$hold_pid" 2>/dev/null
  rm -f "$hold_file"
  record "watcher: a sleep flip in progress drops the deferred wake" "no/yes" "$r"
else
  echo "  skip watcher startup-wake hold (route-watcher.py needs macOS IOKit)"
fi

summary
