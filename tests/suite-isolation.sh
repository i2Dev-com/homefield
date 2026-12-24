#!/usr/bin/env bash
# tests/run-suites.sh keeps the suites away from the caller's HOME and
# LaunchAgents (#369): it runs small made-up suites here, and one that would
# have damaged a real Mac's agents must fail the run.
#
# Run:  bash tests/suite-isolation.sh
# shellcheck disable=SC2016  # the suite bodies expand when they run
set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
agents="$work/home/Library/LaunchAgents"
mkdir -p "$agents" "$work/bin" "$work/own"
echo mine >"$agents/com.homefield.route-watcher.plist"
# Stands in for the machine's launchctl, so the cases also run on Linux.
calls="$work/calls"
: >"$calls"
fake_stub "$work/bin" launchctl CALLS </dev/null
fake_stub "$work/own" launchctl OWN </dev/null

# drive <body>: run-suites.sh over one suite with that body, as a caller whose
# HOME and LaunchAgents folder hold an agent.
drive() {
  printf '%s\n' "$1" >"$work/suite.sh"
  out="$(cd "$ROOT" && env DOCS_ONLY=false HOME="$work/home" HOMEFIELD_LAUNCH_AGENTS_DIR="$agents" \
    CALLS="$calls" OWN="$work/own.log" OWN_BIN="$work/own" PATH="$work/bin:$PATH" \
    bash tests/run-suites.sh "$work/suite.sh" 2>&1)"
  rc=$?
}
mine() { cat "$agents/com.homefield.route-watcher.plist" 2>/dev/null || echo gone; }
target='${HOMEFIELD_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}/com.homefield.route-watcher.plist'

drive 'echo fine'
record "a suite that touches nothing passes" "0/yes" "$rc/$(has "$out" fine)"
drive 'exit 3'
record "a suite's own failure still fails the run" "1" "$rc"
drive "rm -f \"$target\""
record "deleting an agent fails the run, and the caller's stays" "1/yes/mine" \
  "$rc/$(has "$out" 'changed the LaunchAgents')/$(mine)"
drive "echo changed >\"$target\""
record "...so does rewriting one" "1/yes/mine" "$rc/$(has "$out" 'changed the LaunchAgents')/$(mine)"
drive "echo new >\"\$HOME/Library/LaunchAgents/com.homefield.new.plist\""
record "...and adding one" "1/yes" "$rc/$(has "$out" 'changed the LaunchAgents')"
drive 'launchctl unload -w x || true'
record "calling launchctl fails the run, and the machine's is not reached" "1/yes/0" \
  "$rc/$(has "$out" 'called launchctl without a stub')/$(called launchctl)"
drive 'HOME=/nonexistent launchctl load -w x'
record "...also from a suite with a HOME of its own" "1/yes/0" \
  "$rc/$(has "$out" 'called launchctl without a stub')/$(called launchctl)"
drive 'env -i PATH="$PATH" HOME=/nonexistent launchctl list'
record "...and under env -i" "1/yes/0" \
  "$rc/$(has "$out" 'called launchctl without a stub')/$(called launchctl)"
drive 'PATH="$OWN_BIN:$PATH" launchctl list'
record "a suite with its own launchctl stub passes" "0" "$rc"

summary
