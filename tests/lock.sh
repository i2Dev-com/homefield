#!/bin/bash
# The per-Mac directory locks (bin/lib/lock.sh): who counts as a live owner,
# the take-over of a lock whose owner is gone, and the owner-checked release.
# shellcheck disable=SC2016  # the bash -c bodies expand their own variables
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
# shellcheck source=bin/lib/lock.sh
. "$ROOT/bin/lib/lock.sh"

work="$(mktemp -d)"
holder=""
cleanup() {
  [ -z "$holder" ] || kill "$holder" 2>/dev/null || true
  chmod -R u+w "$work" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
lock="$work/x.lock"

# hold <command line>: a live process with that command line owns the lock.
hold() {
  mkdir -p "$lock"
  bash -c 'exec -a "$1" sleep 30' _ "$1" &
  holder=$!
  printf '%s\n' "$holder" >"$lock/pid"
  # The exec is what gives it the command line: wait for it, not for a time.
  local n=0
  until case "$(ps -p "$holder" -o command= 2>/dev/null)" in "$1"*) true ;; *) false ;; esac; do
    n=$((n + 1)); [ "$n" -lt 100 ] || break
    /bin/sleep 0.05
  done
}
drop() {
  [ -z "$holder" ] || { kill "$holder"; wait "$holder"; } 2>/dev/null
  holder=""
  rm -rf "$lock"
}
mine() { [ "$(lock_owner "$lock")" = "$$" ] && echo mine || echo "not mine"; }
left() { find "$work" -name 'x.lock.*' | wc -l | tr -d ' '; }

lock_acquire "$lock"; rc=$?
record "a free lock is taken and names this process" "0/mine" "$rc/$(mine)"
lock_release "$lock"
record "...and released" "no" "$([ -e "$lock" ] && echo yes || echo no)"

hold "/opt/homefield/bin/homefield update --auto"
lock_acquire "$lock"; rc=$?
record "a live homefield owner: stands down at once, the lock untouched" "1/$holder" "$rc/$(lock_owner "$lock")"
lock_acquire "$lock" 2; rc=$?
record "...and after the bounded wait" "1/$holder" "$rc/$(lock_owner "$lock")"
lock_release "$lock"
record "a release by another process leaves the lock" "$holder" "$(lock_owner "$lock")"
out="$(ps() { return 1; }; lock_acquire "$lock"; echo $?)"
record "a live owner whose command line cannot be read keeps the lock" "1/$holder" "$out/$(lock_owner "$lock")"
drop

hold "/opt/homefield/bin/homefield update"
( /bin/sleep 0.3; kill "$holder" ) 2>/dev/null &
lock_acquire "$lock" 100; rc=$?
record "an owner that goes away during the wait: taken" "0/mine" "$rc/$(mine)"
drop

hold "/usr/bin/unrelated"
lock_acquire "$lock"; rc=$?
record "a pid recycled onto an unrelated process: taken over" "0/mine/0" "$rc/$(mine)/$(left)"
drop

for pid in 99999999 garbage -1; do
  mkdir "$lock"; printf '%s\n' "$pid" >"$lock/pid"
  lock_acquire "$lock"; rc=$?
  record "an owner pid of ${pid}: taken over" "0/mine/0" "$rc/$(mine)/$(left)"
  drop
done

mkdir "$lock"
lock_acquire "$lock" 0 2; rc=$?
record "a lock that never names an owner: taken over" "0/mine/0" "$rc/$(mine)/$(left)"
drop

# The replacement case: the owner a contender saw is not the owner any more.
mkdir "$lock"; printf '4242\n' >"$lock/pid"
lock_steal "$lock" 99999999; rc=$?
record "a take-over leaves a lock that has changed hands" "1/4242" "$rc/$(lock_owner "$lock")"
drop

# A contender killed between its claim and its rename leaves the claim behind.
mkdir -p "$lock/claim"; printf '99999999\n' >"$lock/pid"
lock_acquire "$lock"; rc=$?
record "a take-over abandoned midway: the claim expires, taken over" "0/mine/0" "$rc/$(mine)/$(left)"
drop

# A lock that cannot be moved must end in a refusal, not a loop.
mkdir -p "$work/ro/x.lock"; printf '99999999\n' >"$work/ro/x.lock/pid"
chmod a-w "$work/ro"
out="$(/bin/bash -c '. "$1"; lock_acquire "$2"; echo $?' _ "$ROOT/bin/lib/lock.sh" "$work/ro/x.lock")"
record "a dead owner's lock that cannot be moved: refused, bounded" "1" "$out"
chmod u+w "$work/ro"

# Eight contenders over a dead owner's lock, each a homefield command: the
# critical section is a mkdir that fails if two are ever inside it. Repeated,
# since what is under test is a race.
# The command line carries an argument, as a real one always does: Linux's ps
# drops a trailing space, and an owner it hides from the check is stolen from.
rounds=10
: >"$work/entered"
for _ in $(seq "$rounds"); do
  mkdir "$lock"; printf '99999999\n' >"$lock/pid"
  pids=""
  for _ in 1 2 3 4 5 6 7 8; do
    bash -c '. "$1"
      lock_acquire "$2" 600 || { echo refused >>"$3/refused"; exit 1; }
      mkdir "$3/inside" 2>/dev/null || echo overlap >>"$3/overlap"
      echo in >>"$3/entered"
      /bin/sleep 0.01
      rmdir "$3/inside" 2>/dev/null
      lock_release "$2"' _ "$ROOT/bin/lib/lock.sh" "$lock" "$work" "/opt/bin/homefield fleet" &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid"; done
done
record "eight contenders, ${rounds} rounds: all served, never two at once, nothing left" "$((rounds * 8))/no/no/0" \
  "$(wc -l <"$work/entered" | tr -d ' ')/$([ -e "$work/overlap" ] && echo yes || echo no)/$([ -e "$lock" ] && echo yes || echo no)/$(left)"

summary
