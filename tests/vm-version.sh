#!/usr/bin/env bash
# The HomeField version a VM was last upgraded with (#379): when it counts as
# behind this Mac's, and how status and diagnose say so, for a stopped VM too.
#
# The real st_collect, dg_collect_vm and renderers run; the VM and GitHub are
# functions that answer from the environment.
#
# Run:  bash tests/vm-version.sh
# Exit: 0 when every case passes, 1 otherwise.
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tool="$work/tool"
mkdir -p "$tool" "$work/state"
cp -R "$ROOT/bin" "$ROOT/vm" "$tool/"

cat >"$work/harness.sh" <<EOF
HOMEFIELD_SOURCE_ONLY=1
. "$tool/bin/homefield"
command() { return 0; }
vm_instances() { echo homefield; }
vm_status() { echo "\${VM_ST:-Stopped}"; }
registered() { return 0; }
job_running() { return 1; }
npm_state() { return 0; }
runner_setting() { :; }
runner_service_state() { return 0; }
guest() { :; }
# dg <renderer>: diagnose's VM half alone.
dg() {
  dg_collect_guest() { DG_REG="\${REG:-yes}"; }
  dg_reset; dg_collect_vm; dg_collect_version; DG_WATCHER=off HOMEFIELD_DIAGNOSE_SKIP_PREREQS=1
  "\$1"
  echo "problems: \${#DG_P_MSG[@]}"
}
"\$@"
EOF

A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
run() {
  out="$(env -i HOME="$work" PATH="$PATH" HOMEFIELD_STATE_DIR="$work/state" VM_ST="${VM_ST:-}" REG="${REG:-}" \
    bash "$work/harness.sh" "$@" 2>&1 </dev/null)"
  rc=$?
}
# behind <tool ref> <tool commit> <the VM's record>
behind() {
  printf 'repo=x/y\nref=%s\ncommit=%s\n' "$1" "$2" >"$tool/.homefield-ref"
  printf 'tool_version=%s\n' "$3" >"$work/state/homefield.state"
  run vm_version_behind
  [ "$rc" = 0 ] && echo behind || echo same
}
record "same version" same "$(behind v0.2.0 $B "v0.2.0 $B")"
record "older version" behind "$(behind v0.2.0 $B "v0.1.0 $A")"
record "same branch, another commit" behind "$(behind main $B "main $A")"
record "a short commit on either side" same/same "$(behind v0.2.0 $B "v0.2.0 ${B:0:7}")/$(behind v0.2.0 ${B:0:7} "v0.2.0 $B")"
record "Homebrew (no commit): the ref decides" same/behind "$(behind v0.2.0 "" "v0.2.0 ")/$(behind v0.2.0 "" "v0.1.0 ")"
record "a Homebrew copy and an install.sh copy of one release" same/same "$(behind v0.2.0 $B "v0.2.0 ")/$(behind v0.2.0 "" "v0.2.0 $B")"
record "...of two releases" behind/behind "$(behind v0.2.0 $B "v0.1.0 ")/$(behind v0.2.0 "" "v0.1.0 $A")"
record "no record, or a checkout's" behind/behind "$(behind v0.2.0 $B "")/$(behind v0.2.0 $B checkout)"

behind v0.2.0 $B "v0.1.0 $A" >/dev/null
note="last upgraded with HomeField v0.1.0 (aaaaaaa), and this Mac has v0.2.0 (bbbbbbb): bin/homefield upgrade --instance homefield"
run cmd_status
record "status, a stopped VM: says so, and still exits 0" "0/yes" "$rc/$(has "$out" "homefield: $note")"
run cmd_status --json
record "status --json, a stopped VM" "0/yes" "$rc/$(has "$out" '"homefield": {"installed": "v0.2.0 (bbbbbbb)", "vm": "v0.1.0 (aaaaaaa)", "vm_behind": true}')"
VM_ST=Running run cmd_status
record "status, a running VM: the same" "0/yes" "$rc/$(has "$out" "homefield: $note")"
run dg dg_render_human
record "diagnose, a stopped VM: a note beside its one problem" "yes/yes" "$(has "$out" "Note: VM homefield: $note")/$(has "$out" "problems: 1")"
VM_ST=Running run dg dg_render_human
record "diagnose, a running VM: a note, and no problem" "yes/yes" "$(has "$out" "Note: VM homefield: $note")/$(has "$out" "problems: 0")"
VM_ST=Running REG=no run dg dg_render_human
record "...unless it is not registered: upgrade would refuse it" no "$(has "$out" "bin/homefield upgrade")"
run dg dg_render_json
record "diagnose --json" yes "$(has "$out" '"vm_behind": true}')"

printf 'ever_registered=1\n' >"$work/state/homefield.state"
run cmd_status
record "no record: status says that" yes "$(has "$out" "homefield: there is no record of the HomeField version it was last upgraded with, and this Mac has v0.2.0")"
rm -f "$tool/.homefield-ref"
run cmd_status
record "a checkout has no version to compare: nothing is said" no "$(has "$out" "this Mac has")"
run cmd_status --json
record "...and --json has nulls" yes "$(has "$out" '"homefield": {"installed": null, "vm": null, "vm_behind": null}')"

summary
