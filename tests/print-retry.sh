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
# the retry rests on: byte-identical output, the right stream, and a
# persistent failure reported once, not three times.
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

# A persistent failure must still fail, and only the last attempt may
# complain: retries are silent, the third attempt is the one reported.
errfile="$(mktemp)"
hf_print gone >&- 2>"$errfile"; rc=$?
record "hf_print: a closed stdout still fails" "nonzero" "$(nonzero "$rc")"
record "hf_print: the failure is reported once, not per attempt" "1" \
  "$(grep -c 'write error' "$errfile" || true)"
rm -f "$errfile"

# Under set -e, a persistent failure still ends the caller (the retry must
# not swallow a real write error); a successful print lets it carry on.
(
  set -e
  hf_print ok-line >/dev/null
  hf_print gone >&- 2>/dev/null
  echo "should not reach"
) >/dev/null 2>&1; rc=$?
record "hf_print under set -e: persistent failure still stops the caller" "nonzero" "$(nonzero "$rc")"

summary
