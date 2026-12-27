#!/usr/bin/env bash
# tests/print-retry.sh — hf_print, the progress/warning emitter (#386).
#
# A builtin echo/printf to a pipe can fail with "write error: Interrupted
# system call" on macOS's bash 3.2; under set -e that used to end a command
# part-way through a mutation. hf_print retries the line, and only a failure
# that persists (closed fd, full disk) still fails the caller.
#
# The EINTR itself is not reproduced here: it took ~1 in 600 piped runs to
# appear, and no way to force it was found. What is pinned is the contract
# the retry rests on: byte-identical output, the right stream, a write that
# recovers on retry, and a persistent failure still failing the caller.
#
# Run:  bash tests/print-retry.sh
# Exit: 0 when every case passes, 1 otherwise.

set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib.sh
. "$ROOT/tests/lib.sh"
# shellcheck source=bin/lib/emit.sh
. "$ROOT/bin/lib/emit.sh"

out="$(hf_print hello world)"; rc=$?
record "hf_print: joins args with one space and a newline" "hello world" "$out"
record "hf_print: exits 0" "0" "$rc"

# shellcheck disable=SC2016 # single quotes are the point: nothing must expand
out="$(hf_print 'a\nb %s $x')"; rc=$?
# shellcheck disable=SC2016
record "hf_print: backslashes and % stay literal" 'a\nb %s $x' "$out"

out="$(hf_print --stderr warn-line 2>/dev/null)"; rc=$?
record "hf_print --stderr: nothing on stdout" "" "$out"
record "hf_print --stderr: exits 0" "0" "$rc"
err="$(hf_print --stderr warn-line 2>&1 >/dev/null)"
record "hf_print --stderr: the line goes to stderr" "warn-line" "$err"

out="$(log something happened)"
record "log: prefixes homefield:" "homefield: something happened" "$out"

err="$(die stopped here 2>&1 >/dev/null)"; rc=$?
record "die: exits 1" "1" "$rc"
record "die: prints the message" "yes" "$(has "$err" 'homefield: stopped here')"

# A persistent failure must still fail. A shadowed printf stands in for the
# write error: bash 3.2 resurrects a closed fd 1 when a later redirection
# opens a file, so `>&-` is not a reliable way to make a write fail there.
# The shadow fails every attempt, so hf_print must give up after three.
rcfile="$(mktemp)"
(
  # shellcheck disable=SC2329 # the shadow is invoked indirectly, by hf_print
  printf() { return 1; }
  hf_print gone
  builtin printf '%s' "$?" > "$rcfile"
) >/dev/null 2>&1
rc="$(cat "$rcfile")"; rm -f "$rcfile"
record "hf_print: a failure that persists still fails" "nonzero" "$(nonzero "$rc")"

# The transient case: two failed writes, then a good one, must print the
# line and succeed — the EINTR shape. The shadow counts its attempts.
outfile="$(mktemp)"; attempts_file="$(mktemp)"
# shellcheck disable=SC2329 # the shadow is invoked indirectly, by hf_print
(
  n=0
  printf() { n=$((n + 1)); [ "$n" -le 2 ] && return 1; builtin printf '%s\n' "${@:2}"; }
  hf_print flaky-line
  builtin printf 'attempts=%s\n' "$n" > "$attempts_file"
) > "$outfile" 2>&1; rc=$?
record "hf_print: a write that recovers on retry prints the line" "flaky-line" "$(cat "$outfile")"
record "hf_print: a write that recovers exits 0" "0" "$rc"
record "hf_print: it retried until the write landed" "attempts=3" "$(cat "$attempts_file")"
rm -f "$outfile" "$attempts_file"

# Under set -e, a persistent failure still ends the caller (the retry must
# not swallow a real write error); a successful print lets it carry on.
# shellcheck disable=SC2329 # the shadow is invoked indirectly, by hf_print
(
  set -e
  printf() { return 1; }
  hf_print gone
  echo "should not reach"
) >/dev/null 2>&1; rc=$?
record "hf_print under set -e: persistent failure still stops the caller" "nonzero" "$(nonzero "$rc")"

summary
