#!/usr/bin/env bash
# The per-VM state file and the installed-tool wrapper helpers.

# The instance's state file on this Mac: what install did that reset has to
# undo, as `key=value` lines. Today one key, group_created=<org>/<group
# name>/<group id>[/<host>], set only when install itself created the runner
# group (a group that was already there is never recorded, so reset never
# deletes it); the host is the one the group lives on, github.com for a
# record written before the host support. Per instance, and outside the
# tool's own directory, which install.sh replaces on every update.
# docs/runbook.md, "Rolling back a failed install".
state_file() { printf '%s/%s.state' "${HOMEFIELD_STATE_DIR:-$HOME/.local/state/homefield}" "$INSTANCE"; }

# state_get <key>: its value, or nothing. The key goes to awk as data (-v),
# not into a sed program: only the fixed group_created key made the sed safe.
state_get() {
  local f
  f="$(state_file)"
  [ -f "$f" ] || return 0
  awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$f"
}

# state_set <key> <value>: written to a temp file next to the state file and
# moved over it, so a reader never sees half a file; other keys are kept.
state_set() {
  local f dir tmp
  f="$(state_file)"
  dir="$(dirname "$f")"
  mkdir -p "$dir" || return 1
  tmp="$(mktemp "$dir/.${INSTANCE}.state.XXXXXX")" || return 1
  {
    [ ! -f "$f" ] || awk -v k="$1" 'index($0, k "=") != 1' "$f"
    printf '%s=%s\n' "$1" "$2"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$f" || { rm -f "$tmp"; return 1; }
}

# tool_version: this copy of the tool as "<ref> <commit>", from what install.sh
# recorded. Homebrew's has no commit, and a git checkout has no record: nothing
# is printed for it.
tool_version() {
  local key value ref="" commit=""
  [ -f "$ROOT/.homefield-ref" ] || return 0
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      ref) ref="$value" ;;
      commit) commit="$value" ;;
    esac
  done <"$ROOT/.homefield-ref"
  [ -z "$ref" ] || printf '%s %s' "$ref" "$commit"
}

# tool_version_text <"ref commit">: the form the reports print.
tool_version_text() {
  local ref="${1%% *}" commit=""
  case "$1" in *" "*) commit="${1#* }" ;; esac
  printf '%s%s' "$ref" "${commit:+ (${commit:0:7})}"
}

# vm_version_record: INSTANCE now has this tool's provisioning (#379). Written
# last by install and upgrade, once everything they provision has it. A checkout
# is recorded as one, so that an older release's record does not stand. "base"
# records it for the reset base instead: a clone has the base's provisioning
# (vm_version_from_base).
vm_version_record() {
  local v key=tool_version
  [ "${1:-}" != base ] || key=base_tool_version
  v="$(tool_version)"
  state_set "$key" "${v:-checkout}" ||
    hf_print --stderr "homefield: could not record the version of ${INSTANCE} in $(state_file); status will call it behind"
}

# vm_version_from_base: INSTANCE was just cloned from its base.
vm_version_from_base() { state_set tool_version "$(state_get base_tool_version)" || true; }

# vm_version_behind: 0 when INSTANCE was last upgraded with another version than
# this tool's, or none is recorded (a VM from before the record). VB_VM and
# VB_TOOL are the two, for the reports. 1 when they match, or when the tool is a
# checkout, which has no version to compare. One of the commits may be short; when
# one is missing (Homebrew's), the refs decide.
VB_VM="" VB_TOOL=""
vm_version_behind() {
  local vc="" tc=""
  VB_VM="$(state_get tool_version)"
  VB_TOOL="$(tool_version)"
  [ -n "$VB_TOOL" ] || return 1
  [ "$VB_VM" != "$VB_TOOL" ] || return 1
  case "$VB_VM" in *" "*) vc="${VB_VM#* }" ;; esac
  tc="${VB_TOOL#* }"
  if [ -n "$vc" ] && [ -n "$tc" ]; then
    case "$vc" in "$tc"*) return 1 ;; esac
    case "$tc" in "$vc"*) return 1 ;; esac
  elif [ "${VB_VM%% *}" = "${VB_TOOL%% *}" ]; then
    return 1
  fi
  return 0
}

# vm_version_note: the sentence for a VM that vm_version_behind found behind.
vm_version_note() {
  local was="there is no record of the HomeField version it was last upgraded with"
  [ -z "$VB_VM" ] || was="last upgraded with HomeField $(tool_version_text "$VB_VM")"
  printf '%s, and this Mac has %s: bin/homefield upgrade --instance %s' "$was" "$(tool_version_text "$VB_TOOL")" "$INSTANCE"
}

# vm_version_json <0|1>: the same for --json, after vm_version_behind; behind is
# null when the tool has no version to compare.
vm_version_json() {
  local vm="" tool="" behind=null
  [ -z "$VB_VM" ] || vm="$(tool_version_text "$VB_VM")"
  if [ -n "$VB_TOOL" ]; then
    tool="$(tool_version_text "$VB_TOOL")"
    behind="$([ "$1" = 1 ] && echo true || echo false)"
  fi
  printf '{"installed": %s, "vm": %s, "vm_behind": %s}' "$(json_nstr "$tool")" "$(json_nstr "$vm")" "$behind"
}

# The catch-up mark (#379): `update --auto` in patch mode leaves one for a VM
# that is behind but stopped or busy, and the demand scaler upgrades that VM
# before it stops it for being idle. It carries the owner's opt-in, so it goes
# when auto-update is turned off, and the version it was left for. A second line,
# "retry", means the scaler has started that upgrade and not finished it.
catch_up_file() { printf '%s/%s.catch-up' "${HOMEFIELD_STATE_DIR:-$HOME/.local/state/homefield}" "$INSTANCE"; }
catch_up_mark() {
  mkdir -p "$(dirname "$(catch_up_file)")" && printf '%s\n' "$(tool_version)" >"$(catch_up_file)"
}
catch_up_due() {
  local f
  f="$(catch_up_file)"
  [ -f "$f" ] && [ "$(head -n 1 "$f")" = "$(tool_version)" ] && vm_version_behind
}
catch_up_clear_all() { rm -f "${HOMEFIELD_STATE_DIR:-$HOME/.local/state/homefield}"/*.catch-up; }

# Where install.sh put the tool: the same defaults as install.sh's
# HOMEFIELD_HOME and pick_bin_dir. install.sh cannot be sourced from here (it
# runs on load), so the two are kept in step by hand, and tests/reset.sh
# removes a wrapper that install.sh itself wrote.
tool_install_dir() { printf '%s' "${HOMEFIELD_HOME:-$HOME/.local/share/homefield}"; }

# tool_bin_dirs: every place the command can be; the Homebrew prefix install.sh
# found then may not be the one found now.
tool_bin_dirs() {
  local prefix
  if [ -n "${HOMEFIELD_BIN_DIR:-}" ]; then
    printf '%s\n' "$HOMEFIELD_BIN_DIR"
    return 0
  fi
  if command -v brew >/dev/null 2>&1 && prefix="$(brew --prefix 2>/dev/null)" && [ -n "$prefix" ]; then
    printf '%s\n' "$prefix/bin"
  fi
  printf '%s\n' "$HOME/.local/bin"
}

# tool_wrappers: the `homefield` commands that run this install dir, one per
# line. install.sh's write_wrapper only replaces a regular file whose last line
# runs <dir>/bin/homefield; this also needs the line to name the install dir
# being removed, so another installation's command is left alone.
tool_wrappers() {
  local install_dir dir
  install_dir="$(tool_install_dir)"
  while IFS= read -r dir; do
    if [ -f "$dir/homefield" ] && [ ! -L "$dir/homefield" ] &&
      grep -qxF "exec \"${install_dir}/bin/homefield\" \"\$@\"" "$dir/homefield"; then
      printf '%s\n' "$dir/homefield"
    fi
  done < <(tool_bin_dirs)
  return 0
}

# tool_dir: the install dir, if install.sh put it there (it writes
# .homefield-ref; a git checkout has none) and it is a path install.sh would
# have accepted. Nothing otherwise.
tool_dir() {
  local dir dir_re='^/[A-Za-z0-9_./@+ -]+$'
  dir="$(tool_install_dir)"
  if [[ "$dir" =~ $dir_re && "$dir" != *..* && "$dir" != "$HOME" ]] &&
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$dir/.homefield-ref" ]; then
    printf '%s\n' "$dir"
  fi
  return 0
}
