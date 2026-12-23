#!/usr/bin/env bash
# The per-Mac directory locks: the scaler's scale.lock (its tick, update's
# apply, the uninstall/reset prune) and preflight's image-cache lock.
#
# The lock is <dir>, and <dir>/pid names the owner. Creating that file is the
# atomic test-and-set (lock_create), not the mkdir: some mkdir commands (uutils,
# the coreutils of recent Ubuntu releases) can report success for a directory
# another process has just made. A lock whose
# owner is gone is taken over by renaming it aside (lock_steal), never by
# deleting it in place, which could delete the lock another contender has just
# taken.
#
# These functions set no trap. Bash has one EXIT trap per shell and update,
# fleet watch and the pre-fetch each have their own cleanup in it, so a caller
# that can die while it holds a lock calls lock_release from its own trap;
# lock_release is a no-op for a lock this process does not hold.

# lock_create <file> [text]: create the file with that content, 0 only when this
# call made it. noclobber opens with O_EXCL, so of several callers one wins.
lock_create() {
  { (set -C; printf '%s\n' "${2:-}" >"$1"); } 2>/dev/null
}

# lock_owner <dir>: the pid the lock names, or nothing.
lock_owner() {
  local pid=""
  { IFS= read -r pid <"$1/pid"; } 2>/dev/null || pid=""
  printf '%s' "$pid"
}

# lock_owner_live <pid>: whether the owner is a running homefield command. A pid
# that answers kill -0 can be a recycled one — an unrelated process that
# inherited the number — so the command line is asked too, and any homefield
# command counts, however it was started (bin/homefield, ./homefield, the
# homefield on the PATH): the locks are shared between commands. A live process whose
# command line cannot be read counts as the owner: stealing from a live one is
# the interleaving the lock exists to prevent, and one that has just exited
# fails the next kill -0.
lock_owner_live() {
  local cmd
  case "$1" in '' | *[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null || return 1
  cmd="$(ps -p "$1" -o command= 2>/dev/null)" || cmd=""
  case "$cmd" in
    '' | *"homefield "*) return 0 ;;
  esac
  return 1
}

# lock_steal <dir> <pid>: move aside a lock whose owner (<pid>, or empty for a
# lock that never named one) was found gone. 1 when this process did not.
# A rename alone is not enough: a contender that read the dead owner and then
# lost the race would rename the winner's new lock. So the right to move it is
# claimed first, with a file inside the lock itself, and the owner is read
# again under the claim: a dead owner cannot release and nobody else may move
# the directory, so while it still names <pid> it is the lock that was judged.
# (A lock with no pid proves less; the wait before its take-over covers it.)
lock_steal() {
  local trash="$1.stolen.$$.$RANDOM"
  lock_create "$1/claim" || return 1
  if [ "$(lock_owner "$1")" != "$2" ]; then
    rm -f "$1/claim" 2>/dev/null || true
    return 1
  fi
  mv "$1" "$trash" 2>/dev/null || return 1
  rm -rf "${trash:?}" 2>/dev/null || true
}

# lock_acquire <dir> [busy tries] [undescribed tries]: 0 when this process holds
# the lock. A live owner is waited for at most <busy tries> times 0.1 s; the
# default, 0, stands down at once. A lock with no pid yet may have an owner
# between its mkdir and its write, so it is taken over only after <undescribed
# tries> times 0.1 s (default 50). The parent directory must exist.
lock_acquire() {
  local dir="$1" busy="${2:-0}" undescribed="${3:-50}" pid waited=0 unnamed=0 stuck=0
  while :; do
    if mkdir "$dir" 2>/dev/null; then
      if lock_create "$dir/pid" "$$"; then
        [ "$(lock_owner "$dir")" != "$$" ] || return 0
      elif [ -d "$dir" ] && [ -z "$(lock_owner "$dir")" ]; then
        # The directory is there but takes no pid (a full disk). Bounded, like
        # a lock that cannot be moved.
        stuck=$((stuck + 1))
        [ "$stuck" -lt 20 ] || return 1
      fi
      # Another contender owns it, or took it over meanwhile: contend again.
    fi
    pid="$(lock_owner "$dir")"
    if lock_owner_live "$pid"; then
      [ "$waited" -lt "$busy" ] || return 1
      waited=$((waited + 1))
    elif [ -z "$pid" ] && [ "$unnamed" -lt "$undescribed" ]; then
      unnamed=$((unnamed + 1))
    elif lock_steal "$dir" "$pid"; then
      unnamed=0
      continue
    else
      # Another contender got there first, or it died between its claim and
      # its rename (the claim is dropped once, after a second), or the lock
      # cannot be moved at all: bounded, so that never spins.
      stuck=$((stuck + 1))
      [ "$stuck" != 10 ] || rm -f "$dir/claim" 2>/dev/null || true
      [ "$stuck" -lt 20 ] || return 1
    fi
    /bin/sleep 0.1 2>/dev/null || /bin/sleep 1 2>/dev/null || true
  done
}

# lock_release <dir>: drop the lock, only if it is still this process's: a
# release after a take-over must not remove the new owner's lock. Renamed first,
# so that a contender never sees it half deleted.
lock_release() {
  local trash="$1.released.$$.$RANDOM"
  [ "$(lock_owner "$1")" = "$$" ] || return 0
  mv "$1" "$trash" 2>/dev/null || return 0
  rm -rf "${trash:?}" 2>/dev/null || true
}
