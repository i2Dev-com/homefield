#!/bin/bash
# Run every test suite: the CI "Test suites" step, and a local convenience
# (`bash tests/run-suites.sh`). lib.sh and fakes.sh are helpers, not suites,
# and this script is the driver, not a suite.
#
# The suites run in a bounded worker pool instead of one by one: they are
# independent processes whose cost is spawning thousands of short-lived
# stub commands, and run sequentially they sum to minutes that the pool
# collapses to roughly the slowest few. TEST_CONCURRENCY overrides the pool
# size (the default is the machine's CPU count, capped at 8 — more workers
# than that buys nothing on a CI runner and only multiplies the process
# trees). Each suite's output is captured and printed in order afterwards,
# so the log reads like the sequential loop this replaced, with one
# ::group:: per suite. A failing suite does not stop the others: every
# failure is reported, and the exit status is 1 when any failed.
# Suites named as arguments run instead of the whole list.
#
# No suite gets the caller's HOME (#369). Each runs with a throwaway one that
# holds decoy LaunchAgents, and fails if it changes them or calls launchctl
# without a stub of its own: on a Mac that uses HomeField, that suite would
# have taken down the real agents. The decoys are not valid plists, so even
# the real launchctl, reached by its full path, has nothing to act on.
# DOCS_ONLY=true runs only the release-refs check, as CI's docs-only
# short-circuit did before this script existed.
set -uo pipefail

if [ "${DOCS_ONLY:-false}" = "true" ]; then
  echo "::group::tests/release-refs.sh"
  bash tests/release-refs.sh
  rc=$?
  echo "::endgroup::"
  exit "$rc"
fi

concurrency="${TEST_CONCURRENCY:-}"
if [ -z "$concurrency" ]; then
  concurrency="$(nproc 2>/dev/null)" ||
    concurrency="$(sysctl -n hw.ncpu 2>/dev/null)" ||
    concurrency=4
fi
case "$concurrency" in '' | *[!0-9]*) concurrency=4 ;; esac
[ "$concurrency" -ge 1 ] || concurrency=4
[ "$concurrency" -le 8 ] || concurrency=8

suites=""
[ $# -gt 0 ] || set -- routing-guard/tests/run.sh tests/*.sh
for suite in "$@"; do
  case "$suite" in
    tests/lib.sh | tests/fakes.sh | tests/run-suites.sh) continue ;;
  esac
  suites="$suites $suite"
done

work="$(mktemp -d)" || exit 1
trap 'rm -rf "$work"' EXIT
export WORKDIR="$work"
unset HOMEFIELD_LAUNCH_AGENTS_DIR

# Only where there is a launchctl to shadow: on Linux the suites must keep
# seeing none.
export SHADOW_LAUNCHCTL=""
if command -v launchctl >/dev/null 2>&1; then SHADOW_LAUNCHCTL=1; fi

# The pool: xargs keeps $concurrency suites running, feeding the next one
# as a worker frees. Each suite writes its own log, exit code, and wall
# time; the ordered report below prints them.
# $suites is one space-separated line (the shape the state files use), split
# into one suite per line deliberately; the xargs body is a bash -c program
# that expands its own vars.
# shellcheck disable=SC2086,SC2016
printf '%s\n' $suites |
  xargs -P "$concurrency" -n 1 bash -c '
    suite="$1"
    base="${suite//\//.}"
    log="$WORKDIR/$base.log"
    home="$WORKDIR/$base.home"
    agents="$home/Library/LaunchAgents"
    mkdir -p "$agents"
    for name in route-watcher update webhook; do
      echo "decoy $name" >"$agents/com.homefield.$name.plist"
    done
    cp -R "$agents" "$home.before"
    # The log path is written into the stub: suites set a HOME of their own
    # and run the tool under env -i, so neither may decide where it logs.
    calls="$WORKDIR/$base.launchctl"
    if [ -n "$SHADOW_LAUNCHCTL" ]; then
      mkdir "$WORKDIR/$base.bin"
      printf "#!/bin/sh\necho \"launchctl \$*\" >>\"%s\"\n" "$calls" >"$WORKDIR/$base.bin/launchctl"
      chmod +x "$WORKDIR/$base.bin/launchctl"
      PATH="$WORKDIR/$base.bin:$PATH"
    fi
    t0=$(date +%s)
    HOME="$home" bash "$suite" >"$log" 2>&1
    rc=$?
    if ! diff -r "$home.before" "$agents" >>"$log" 2>&1; then
      echo "run-suites: $suite changed the LaunchAgents under its HOME; give it a scratch HOME" >>"$log"
      rc=1
    fi
    if [ -e "$calls" ]; then
      cat "$calls" >>"$log"
      echo "run-suites: $suite called launchctl without a stub of its own" >>"$log"
      rc=1
    fi
    echo "$rc" >"$WORKDIR/$base.rc"
    echo $(( $(date +%s) - t0 )) >"$WORKDIR/$base.time"
    ' _

status=0
for suite in $suites; do
  base="${suite//\//.}"
  echo "::group::$suite"
  cat "$work/$base.log"
  rc="$(cat "$work/$base.rc" 2>/dev/null || echo 1)"
  echo "::endgroup::"
  if [ "$rc" -ne 0 ]; then
    echo "::error::$suite failed"
    status=1
  fi
done

# The wall clock the step reports does not say where it went: with the
# pool, the slowest suite is the floor, and this is how the next
# optimization target shows itself.
echo "::group::Suite wall times (slowest first)"
for suite in $suites; do
  base="${suite//\//.}"
  printf '%5ss  %s\n' "$(cat "$work/$base.time" 2>/dev/null || echo '?')" "$suite"
done | sort -rn
echo "::endgroup::"
exit "$status"