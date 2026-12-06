#!/usr/bin/env python3
"""Text helpers for `bin/homefield adopt`, which downloads a repository's
workflow files and needs three things from them: the routing-guard
steps, cache keys that lack the architecture, and the guard step to suggest.
Stdlib only, and no YAML parser: the workflow text is read line by line, which
is enough for the shapes GitHub workflows take and fails safe (a guard it
cannot read counts as no guard, so adopt does not switch the repository on).

A guard is a step that uses ACTION_PATH (the owner and repository compared
without case) at RELEASE, the release whose rules this copy's routing_guard.py
checks, or at a full commit SHA (accepted with a warning), and that can run on
a pull request: see check_guard. Other releases, major-only tags (@v3),
branches and any other ref are not recognized: adopt cannot vouch for rules it
does not have.

  adopt.py guards DIR       one line per step that uses some routing guard:
                            file:line <TAB> status <TAB> label <TAB> blocking
                            <TAB> warnings <TAB> events
                            <TAB> dependabot <TAB> fallback <TAB> arch <TAB> job
                            entries (spaces). status is ok (a usable guard),
                            blocked (a recognized routing-guard step that
                            cannot run on pull requests) or source (not an
                            action adopt recognizes, or a step whose with:
                            adopt cannot read). blocking and warnings
                            are texts joined by ";", or "-" when there are
                            none. events (spaces), dependabot, fallback and
                            arch are the step's `with:` values, or the
                            defaults when it sets none; "-" is a value set to
                            nothing. The job entries
                            come last because they may be empty.
  adopt.py cache-keys DIR   one line per cache key that has runner.os and not
                            runner.arch: file:line: text
  adopt.py guard-snippet [--label L] [--events E] [--dependabot D]
                            [--fallback F] [--jobs a.yml:x,b.yml:y]
                            the guard step to add to a workflow; an option
                            appears only when it is not the default
  adopt.py setup DIR OUT --expression EXPR [--label L] [--events E]
                            [--dependabot D] [--fallback F] [--jobs a.yml:x,...]
                            stage the `homefield adopt --setup` rewrite (route
                            every pull-request job on a GitHub-hosted image,
                            add runner.arch to those files' cache keys, and
                            make the guard list exactly the routed jobs): DIR
                            is read, OUT gets every workflow with the changes
                            applied, and one TAB-separated line is printed per
                            routed job (`ROUTED<TAB>file:job`) and per written
                            file (`FILE<TAB>name`). Exit 1 with the reason on
                            stderr when there is nothing to route.
  adopt.py contents-payload FILE SHA MESSAGE BRANCH
                            the JSON body of a Contents API PUT writing FILE
                            to BRANCH with MESSAGE; SHA is "none" for a new
                            file
  adopt.py quote TEXT       TEXT percent-encoded for a URL path
  adopt.py verify-run       stdin: the JSON of `gh run list --json databaseId,
                            status,url,displayTitle`. Prints the first run as
                            id, status, url and title joined by SEP (nothing
                            for an empty list)
  adopt.py verify-attempt   stdin: the JSON of a workflow run. Prints its
                            run_attempt
  adopt.py verify-status    stdin: the JSON of a workflow run. Prints its
                            status
  adopt.py verify-jobs ATTEMPT
                            stdin: the JSON of the jobs of a run, one object
                            per page as `gh api --paginate` prints them. Prints
                            one line per job whose run_attempt is greater than
                            ATTEMPT (jobs of an earlier attempt can still be
                            listed right after a re-run): name, status,
                            conclusion, runner_name and labels (joined by ",")
                            separated by SEP; absent values are empty
"""
import argparse
import base64
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

# The release the snippet adopt prints pins, and that docs/adopting.md and the
# README tell consumers to pin; tests/adopt.sh checks that the docs still say
# it. Bump it when a release is cut.
RELEASE = "v0.6.1"
REPO = "i2Dev-com/homefield"
ACTION_PATH = f"{REPO}/routing-guard"
ACTION = f"{ACTION_PATH}@{RELEASE}"
# Where generated files and the adopt --setup pull request send readers: an
# absolute link, because both land in the consumer's repository, where a
# relative docs/adopting.md does not exist. Pinned to this copy's release.
GUIDE_URL = f"https://github.com/{REPO}/blob/{RELEASE}/docs/adopting.md"
DEFAULT_LABEL = "homefield-ci"
# The routing-guard options besides the label, and their defaults.
DEFAULT_EVENTS = "pull_request"
DEFAULT_DEPENDABOT = "hosted"
DEFAULT_FALLBACK = "ubuntu-latest"
# The expression's shape (routing_guard.py --mode): guards is the canonical
# multi-clause one, simple the one-clause one whose only guardrail is the
# CI_RUNNER switch. A guard step without a mode input is guards: the input
# arrived when the action learned --mode.
DEFAULT_MODE = "guards"
# The first release that carries --mode (mode: simple). The guard step setup
# writes pins this copy's release (ACTION below), and the checker at a
# release before this one has no mode input: it would fail the very workflows
# setup writes, on their first pull request. So simple mode is refused while
# RELEASE is below this threshold; at v0.5.0 it is above, so the refusal is
# lifted. The environment overrides the threshold for the test suites, which
# exercise this checkout before the release exists.
MODE_RELEASE = "v0.4.0"
# The architecture the guard defaults to, which is the VM adopt sets up:
# bin/homefield refuses a step whose arch is anything else, and checks with the
# step's own value, so what it reports is what CI runs.
DEFAULT_ARCH = "arm64"

# A step or job `uses:`; group 3 is the raw value.
USES = re.compile(r"^(\s*)(-\s+)?uses:\s*(.*?)\s*$")
# An exact release tag other than RELEASE: not recognized, but named as such.
RELEASE_REF = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
SHA_REF = re.compile(r"[0-9a-fA-F]{40}")
# What a step that uses some routing guard (any owner, any ref) has in `uses:`.
STEP_MARKER = "/routing-guard@"
ACTION_DIR = "./.github/workflows/"
# The workflow `homefield adopt --setup` writes the guard step into when the
# repository has none yet.
SETUP_FILE = "homefield-routing.yml"
# The name the generated guard workflow carries (routing_workflow below); the
# verify step never re-runs its runs: it is the check, not a routed job.
GUARD_WORKFLOW_NAME = "HomeField routing"
# A GitHub-hosted image name as routing_guard.py's HOSTED reads it (keep the
# two in step): what a job must ask for today to be routable by setup.
HOSTED_RUNS = re.compile(
    r"""^(\[\s*)?(['"]?)(ubuntu|windows|macos)-[a-z0-9._-]+\2(?(1)\s*\])$""",
    re.IGNORECASE,
)
# A deliberate opt-in built on the CI_RUNNER switch, in either shape: what a
# job already carrying routing asks for, so setup in simple mode does not
# rewrite it. A drift the guard refuses also matches here — setup lists such
# a job and the guard check before anything is sent refuses it, rather than
# setup silently rewriting a hand-written expression.
OPTED_IN = re.compile(r"^\$\{\{\s*vars\.CI_RUNNER == 'local' .*\}\}$")
# The trigger options after which a pull request may not run the workflow.
FILTERS = ("branches", "branches-ignore", "paths", "paths-ignore")
ON_KEY = re.compile(r"^([\"']?)on\1:\s*(.*?)\s*$")
# The top-level `jobs:` key, quoted or not, with an optional value anchor or
# tag (`jobs: &a`, the shape routing_guard.py reads) and nothing else on the
# line: a value there would be inline jobs, which the guard refuses.
JOBS_KEY = re.compile(r"""^([\"']?)jobs\1:(\s+[&!]\S*)?\s*(#.*)?$""")
# A mapping key, plain or quoted (`"continue-on-error": true` is the same key).
KEY = re.compile(r"""^(\s*)(-\s+)?["']?([A-Za-z0-9_-]+)["']?:\s*(.*?)\s*$""")
# A line that opens a block scalar (`key: |`, `- |`, `- key: >-`), as in
# routing_guard.py: group 1 is the indent, 2 the dash, 3 the key.
BLOCK_START = re.compile(r"""^(\s*)(-\s+)?([^\s#][^#]*?:\s+)?(?:[&!]\S*\s+)*[|>][-+0-9]*\s*$""")
CACHE_KEY = re.compile(r"^(\s*)(?:-\s+)?(key|restore-keys):\s*(.*?)\s*$")
# What verify-* print between fields: not whitespace, so that bash's `read`
# keeps an empty field (a job with no runner yet) empty.
SEP = "\x1f"


def read_lines(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return [line.rstrip("\r\n") for line in fh]


def workflow_files(directory):
    # A directory named like a workflow is not one; read_lines would die on it.
    return sorted(
        n
        for n in os.listdir(directory)
        if n.endswith((".yml", ".yaml")) and os.path.isfile(os.path.join(directory, n))
    )


def indent_of(line):
    return len(line) - len(line.lstrip(" "))


def is_blank(line):
    s = line.strip()
    return not s or s.startswith("#")


def in_block(line, base):
    """Whether a line belongs to a block scalar whose key is indented `base`:
    blank, or indented deeper. A comment at the key's own depth or less ends
    it (a deeper one is text, as YAML reads it)."""
    return not line.strip() or indent_of(line) > base


def block_scalar_lines(lines, keys=None):
    """The indexes of the lines that are the text of a block scalar (a
    `run: |` script, a `with: jobs: |` list): not YAML structure, so a `uses:`
    in one is not a step. Same rule as routing_guard.py: blank, or indented
    deeper than the key that opened it. `keys`, when given, limits this to
    blocks whose opening key is one of them (`run`), leaving other blocks —
    such as a cache step's `restore-keys: |` — out, so their lines stay
    editable."""
    inside = set()
    col = None
    for i, line in enumerate(lines):
        code = line.split("#", 1)[0]
        if col is not None:
            if not line.strip() or indent_of(line) > col:
                inside.add(i)
                continue
            col = None
        start = BLOCK_START.match(code)
        if start and (
            keys is None or (start.group(3) or "").strip().rstrip(":").strip("'\"") in keys
        ):
            col = len(start.group(1)) + (len(start.group(2)) if start.group(2) and start.group(3) else 0)
    return inside


def scalar(value):
    """A single-line YAML scalar: no trailing comment, no quotes."""
    value = re.sub(r"(^|\s+)#.*$", "", value).strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    return value


def step_bounds(lines, at):
    """The first and one-past-last line of the step that has its `uses:` on
    line index `at`. A step is a list item; its keys sit two columns right of
    the dash (or on the dash line itself)."""
    m = USES.match(lines[at])
    if m.group(2):
        start, dash = at, len(m.group(1))
    else:
        # `uses:` is a later key of the step: walk up to its `- ` line.
        key_indent = len(m.group(1))
        start = at
        while start > 0:
            line = lines[start]
            if not is_blank(line) and indent_of(line) < key_indent:
                break
            start -= 1
        dash = indent_of(lines[start])
        if not lines[start].lstrip().startswith("-"):
            return at, at + 1
    end = start + 1
    while end < len(lines):
        if not is_blank(lines[end]) and indent_of(lines[end]) <= dash:
            break
        end += 1
    return start, end


def with_values(lines, start, end):
    """(values, flow) for the step's `with:`: its block keys as {key: text}
    (a block scalar, `|`, `>`, with or without - and +, keeps its lines,
    newline-joined), and flow, the 1-based line of a `with:` written on one
    line (`with: {jobs: ...}`), which is not read, or None."""
    key_indent = None
    for i in range(start, end):
        m = KEY.match(lines[i])
        if m and m.group(3) == "uses":
            key_indent = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
            break
    if key_indent is None:
        return {}, None
    values = {}
    flow = None
    i = start
    while i < end:
        m = KEY.match(lines[i])
        here = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0) if m else -1
        if m and m.group(3) == "with" and here == key_indent and scalar(m.group(4)):
            flow = i + 1
        elif m and m.group(3) == "with" and here == key_indent:
            child = None
            i += 1
            while i < end:
                line = lines[i]
                if is_blank(line):
                    i += 1
                    continue
                if indent_of(line) <= key_indent:
                    break
                if child is None:
                    child = indent_of(line)
                km = KEY.match(line)
                if km and indent_of(line) == child:
                    name, rest = km.group(3), km.group(4)
                    if re.match(r"^[|>][+-]?\d*\s*(#.*)?$", rest):
                        block = []
                        i += 1
                        while i < end and in_block(lines[i], child):
                            block.append(lines[i].strip())
                            i += 1
                        values[name] = "\n".join(block)
                        continue
                    values[name] = scalar(rest)
                i += 1
            continue
        i += 1
    return values, flow


def parse_triggers(lines):
    """The workflow's `on:` as {event: {"line": n, "filters": [names]}}, n
    1-based. Reads `on: name`, `on: [a, b]`, `on: {a: ..}` on one line, and
    the block forms (`a:` keys with their options nested, or `- a` items),
    with `on`, "on" and 'on'. Anything else gives no events."""
    events = {}
    for i, line in enumerate(lines):
        m = ON_KEY.match(line)
        if not m:
            continue
        rest = re.sub(r"\s+#.*$", "", m.group(2)).strip()
        if rest and rest[0] in "[{":
            is_map = rest[0] == "{"
            names = re.findall(r"([A-Za-z_]+)\s*:", rest) if is_map else re.split(r"[\s,\[\]]+", rest)
            for name in (n.strip("'\"") for n in names if n):
                if name not in FILTERS:
                    events[name] = {"line": i + 1, "filters": []}
            if is_map and "pull_request" in events:
                events["pull_request"]["filters"] = [f for f in FILTERS if re.search(rf"\b{f}\s*:", rest)]
        elif rest:
            for name in (n.strip("'\"") for n in rest.split(",")):
                if name:
                    events[name] = {"line": i + 1, "filters": []}
        else:
            base = None
            j = i + 1
            while j < len(lines):
                cur = lines[j]
                if is_blank(cur):
                    j += 1
                    continue
                if indent_of(cur) == 0:
                    break
                if base is None:
                    base = indent_of(cur)
                if indent_of(cur) == base:
                    text = cur.strip()
                    km = re.match(r"^[\"']?([A-Za-z0-9_-]+)[\"']?:\s*(.*)$", text)
                    if text.startswith("- "):
                        events[scalar(text[2:])] = {"line": j + 1, "filters": []}
                    elif km:
                        filters = []
                        inline = re.sub(r"\s+#.*$", "", km.group(2))
                        filters += [f for f in FILTERS if re.search(rf"\b{f}\s*:", inline)]
                        k = j + 1
                        while k < len(lines) and (is_blank(lines[k]) or indent_of(lines[k]) > base):
                            fm = KEY.match(lines[k])
                            if fm and fm.group(3) in FILTERS:
                                filters.append(fm.group(3))
                            k += 1
                        events[km.group(1)] = {"line": j + 1, "filters": filters}
                j += 1
        break
    return events


def condition(value):
    """How an `if:` reads: "false" when it is the literal false, which keeps
    the step or job from ever running, and "other" for anything else."""
    text = scalar(value)
    m = re.fullmatch(r"\$\{\{\s*(.*?)\s*\}\}", text)
    if m:
        text = m.group(1)
    return "false" if text.strip().lower() == "false" else "other"


def flag(value):
    """How a boolean such as `continue-on-error:` reads: "true" or "false" for
    the literal (`true`, `${{ true }}`), "other" for any expression, which
    adopt cannot evaluate."""
    text = scalar(value)
    m = re.fullmatch(r"\$\{\{\s*(.*?)\s*\}\}", text)
    if m:
        text = m.group(1)
    text = text.strip().lower()
    return text if text in ("true", "false") else "other"


def parse_jobs(lines):
    """The jobs of the workflow: id, line (1-based), first and one-past-last
    line index, the job-level `if:`, `continue-on-error:` and `runs-on:` as
    (line, value), and a job-level `uses:` (a reusable workflow it calls). A
    job-level key sits at the indent of the job's first child; a step's keys
    are deeper."""
    jobs = []
    top = next((i for i, line in enumerate(lines) if JOBS_KEY.match(line)), None)
    if top is None:
        return jobs
    base = None
    i = top + 1
    while i < len(lines):
        line = lines[i]
        if is_blank(line):
            i += 1
            continue
        if indent_of(line) == 0:
            break
        if base is None:
            base = indent_of(line)
        m = re.match(r"^[\"']?([^\s:#\"']+)[\"']?:\s*(#.*)?$", line.strip())
        if indent_of(line) == base and m:
            end = i + 1
            while end < len(lines) and (is_blank(lines[end]) or indent_of(lines[end]) > base):
                end += 1
            job = {"id": m.group(1), "line": i + 1, "start": i, "end": end, "if": None, "coe": None, "uses": None, "runs_on": None}
            child = next((indent_of(lines[k]) for k in range(i + 1, end) if not is_blank(lines[k])), None)
            for k in range(i + 1, end):
                km = KEY.match(lines[k])
                if km and not km.group(2) and len(km.group(1)) == child:
                    if km.group(3) == "if":
                        job["if"] = (k + 1, km.group(4))
                    elif km.group(3) == "continue-on-error":
                        job["coe"] = (k + 1, km.group(4))
                    elif km.group(3) == "uses":
                        job["uses"] = scalar(km.group(4))
                    elif km.group(3) == "runs-on" and job["runs_on"] is None:
                        job["runs_on"] = (k + 1, km.group(4))
            jobs.append(job)
            i = end
            continue
        i += 1
    return jobs


def step_key(lines, at, key):
    """(line, value) of `key:` in the step with its `uses:` on line index
    `at`, or None."""
    start, end = step_bounds(lines, at)
    m = USES.match(lines[at])
    key_indent = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
    for i in range(start, end):
        km = KEY.match(lines[i])
        if km and km.group(3) == key and len(km.group(1)) + (len(km.group(2)) if km.group(2) else 0) == key_indent:
            return i + 1, km.group(4)
    return None


def check_guard(name, at, files):
    """(blocking, warnings) for the routing-guard step on line index `at` of
    file `name`, given files = {name: {"lines", "events", "jobs"}}: whether it
    can run on a pull request, and what to check when it may not on all of
    them. A workflow with no `pull_request` trigger of its own counts only
    when it is `workflow_call` and a workflow that does trigger on
    `pull_request` calls it from a job (`uses: ./.github/workflows/<file>`).
    That is one level; a deeper chain is not followed, so it fails safe."""
    lines, events, jobs = files[name]["lines"], files[name]["events"], files[name]["jobs"]
    where = f"{name}:{at + 1}"
    blocks, warns = [], []
    job = next((j for j in jobs if j["start"] < at < j["end"]), None)
    if job is None and any(JOBS_KEY.match(line) for line in lines):
        # Fail closed: the step sits in a job adopt could not read (a job
        # written as a flow mapping, say), so its job-level if: and
        # continue-on-error: cannot be checked, and a guard that cannot be
        # checked counts as one that may not run (GHSA-wwwq-2hhr-f9h4).
        blocks.append(
            f"the routing-guard step at {where} cannot be checked: adopt"
            f" could not read the job it sits in from {name}"
        )
    conditions = [(step_key(lines, at, "if"), "its step")]
    if job:
        conditions.append((job["if"], f"its job {job['id']}"))
    for found, what in conditions:
        if not found:
            continue
        if condition(found[1]) == "false":
            blocks.append(f"the routing-guard step at {where} never runs: {what} has an if: that is false (line {found[0]})")
        else:
            warns.append(f"{name}:{found[0]}: {what} has an if: condition")

    # A guard that fails but cannot fail the check is no guard.
    ignored = [(step_key(lines, at, "continue-on-error"), "its step")]
    if job:
        ignored.append((job["coe"], f"its job {job['id']}"))
    for found, what in ignored:
        if not found:
            continue
        kind = flag(found[1])
        if kind == "true":
            blocks.append(f"the routing-guard step at {where} cannot fail the check: {what} has continue-on-error: true (line {found[0]})")
        elif kind == "other":
            warns.append(f"{name}:{found[0]}: {what} has a continue-on-error: condition")

    def trigger(owner, event):
        filters = ", ".join(event["filters"])
        if filters:
            warns.append(f"{owner}:{event['line']}: the pull_request trigger has {filters} filters")

    if "pull_request" in events:
        trigger(name, events["pull_request"])
    else:
        callers = []
        if "workflow_call" in events:
            for other, info in sorted(files.items()):
                if other == name or "pull_request" not in info["events"]:
                    continue
                for caller in info["jobs"]:
                    if caller["uses"] == ACTION_DIR + name:
                        callers.append((other, caller))
        usable, disabled = [], []
        for other, caller in callers:
            cwhere = f"job {caller['id']} at {other}:{caller['line']}"
            if caller["if"] and condition(caller["if"][1]) == "false":
                disabled.append(f"the routing-guard step at {where} never runs: {cwhere}, which calls {name}, has an if: that is false")
            elif caller["coe"] and flag(caller["coe"][1]) == "true":
                disabled.append(f"the routing-guard step at {where} cannot fail the check: {cwhere}, which calls {name}, has continue-on-error: true")
            else:
                usable.append((other, caller, cwhere))
        # One caller that runs is enough: a disabled one beside it is unused.
        if not usable:
            blocks.extend(disabled)
        for other, caller, cwhere in usable:
            trigger(other, files[other]["events"]["pull_request"])
            if caller["if"]:
                warns.append(f"{other}:{caller['if'][0]}: job {caller['id']}, which calls {name}, has an if: condition")
            if caller["coe"] and flag(caller["coe"][1]) == "other":
                warns.append(f"{other}:{caller['coe'][0]}: job {caller['id']}, which calls {name}, has a continue-on-error: condition")
        if not usable and not callers:
            tail = []
            if "pull_request_target" in events:
                tail.append("it runs on pull_request_target, which runs the base branch's workflow files, so the guard would not check the pull request's own")
            if "workflow_call" in events:
                tail.append(f"{name} is only reusable (workflow_call) and no workflow that runs on pull_request calls it with uses: {ACTION_DIR}{name} (adopt follows one level of calls)")
            if not tail:
                tail.append(f"{name} does not run on pull_request" if events else f"adopt could not read the on: of {name}")
            blocks.append(f"the routing-guard step at {where} does not run on pull requests: " + " and ".join(tail))
    return blocks, warns


def option(values, key, default):
    """The step's `with:` value for `key` as one TSV-safe text: the default
    when the step does not set it, "-" when it sets it to nothing (the guard
    refuses that, and adopt must not read it as the default)."""
    if key not in values:
        return default
    return " ".join(re.split(r"[\s,]+", values[key].strip())) or "-"


def opt_words(text):
    """An option value as a set of words in a fixed order, so `events: push,
    schedule` and `events: schedule push` compare equal the way the guard
    reads them."""
    return " ".join(sorted(t for t in re.split(r"[\s,]+", text or "") if t))


def guards(directory):
    """(file:line, status, label, blocking, warnings, events, dependabot,
    fallback, arch, mode, job entries)
    for every step that uses some routing guard. The status is "source" for
    one that is not ACTION_PATH at RELEASE or a full commit SHA (another
    repository, another release, a branch, a major-only tag), "blocked" for one that
    cannot run on a pull request, and "ok" for a usable guard. A step whose
    `with:` adopt cannot read (written on one line, or a label set to nothing)
    is "source" too: adopt cannot vouch for it. Lines that are the text of a
    block scalar are not steps."""
    files = {}
    for name in workflow_files(directory):
        lines = read_lines(os.path.join(directory, name))
        files[name] = {"lines": lines, "events": parse_triggers(lines), "jobs": parse_jobs(lines)}
    found = []
    for name, info in files.items():
        lines = info["lines"]
        text = block_scalar_lines(lines)
        for at, line in enumerate(lines):
            if at in text:
                continue
            m = USES.match(line)
            value = scalar(m.group(3)) if m else ""
            if line.lstrip().startswith("#") or STEP_MARKER not in value:
                continue
            where = f"{name}:{at + 1}"
            path, _, ref = value.partition("@")
            values, flow = with_values(lines, *step_bounds(lines, at))
            jobs = [e for e in re.split(r"[\s,]+", values.get("jobs", "")) if e]
            label = values.get("label", DEFAULT_LABEL)
            sha = SHA_REF.fullmatch(ref) is not None
            if path.lower() != ACTION_PATH.lower() or not (sha or ref == RELEASE):
                reason = f"the routing-guard step at {where} uses {value}, but adopt recognizes {ACTION}, the release this copy of homefield checks with, or a full commit SHA (docs/adopting.md, step 3)"
                if path.lower() == ACTION_PATH.lower() and RELEASE_REF.fullmatch(ref):
                    reason += f". {ref} may have other rules: pin {RELEASE}, or install homefield {ref} (homefield version)"
                found.append((where, "source", label, [reason], [], DEFAULT_EVENTS, DEFAULT_DEPENDABOT, DEFAULT_FALLBACK, DEFAULT_ARCH, DEFAULT_MODE, jobs))
                continue
            unreadable = None
            if flow:
                unreadable = f"the routing-guard step at {where} has its with: on one line (line {flow}), which adopt does not read. Write each option on its own line under with: (docs/adopting.md, step 3)"
            elif not label:
                unreadable = f"the routing-guard step at {where} sets label: to nothing, which the guard refuses. Remove the line to use {DEFAULT_LABEL}, or name the label (docs/adopting.md, step 3)"
            if unreadable:
                found.append((where, "source", label or "-", [unreadable], [], DEFAULT_EVENTS, DEFAULT_DEPENDABOT, DEFAULT_FALLBACK, DEFAULT_ARCH, DEFAULT_MODE, jobs))
                continue
            blocks, warns = check_guard(name, at, files)
            if sha:
                warns.append(f"{where}: pinned to a commit (adopt checks it as it would a release tag)")
            opts = (
                option(values, "events", DEFAULT_EVENTS),
                option(values, "dependabot", DEFAULT_DEPENDABOT),
                option(values, "fallback", DEFAULT_FALLBACK),
                option(values, "arch", DEFAULT_ARCH),
                option(values, "mode", DEFAULT_MODE),
            )
            found.append((where, "blocked" if blocks else "ok", label, blocks, warns, *opts, jobs))
    return found


def cache_keys(directory):
    """Cache `key:` and `restore-keys:` text with runner.os and no runner.arch.
    A text heuristic: it does not know which action the key belongs to, only
    that a key built from the OS alone is shared between the hosted x86-64
    runners and the arm64 VM. Block scalars (restore-keys: |) are followed.
    Lines inside a `run: |` script are script text, not a cache step's
    option, and are skipped (the same rule setup_plan reads by)."""
    hits = []
    for name in workflow_files(directory):
        lines = read_lines(os.path.join(directory, name))
        scripts = run_script_lines(lines)
        i = 0
        while i < len(lines):
            m = CACHE_KEY.match(lines[i]) if i not in scripts and not lines[i].lstrip().startswith("#") else None
            if not m:
                i += 1
                continue
            base, rest = len(m.group(1)), m.group(3)
            checked = [(i, rest)]
            if re.match(r"^([|>][+-]?\d*)?\s*(#.*)?$", rest):
                j = i + 1
                while j < len(lines) and in_block(lines[j], base):
                    if lines[j].strip():
                        checked.append((j, lines[j].strip()))
                    j += 1
                i = j - 1
            for at, text in checked:
                text = re.sub(r"\s+#.*$", "", text)
                if "runner.os" in text and "runner.arch" not in text:
                    hits.append(f"{name}:{at + 1}: {text}")
            i += 1
    return hits


def guard_snippet(label, jobs, events=DEFAULT_EVENTS, dependabot=DEFAULT_DEPENDABOT, fallback=DEFAULT_FALLBACK, mode=DEFAULT_MODE):
    """The `with:` block of a routing-guard step. In guards mode the shape is
    today's: the mode input is the action's default, so it is not written. In
    simple mode the mode input is written and events/dependabot are not: the
    one-clause expression routes every event, and the guard refuses them."""
    entries = jobs or ["ci.yml:<job-id>"]
    out = [
        "      - name: Routing guard",
        f"        uses: {ACTION}",
        "        with:",
        "          jobs: |",
    ]
    out += [f"            {e}" for e in entries]
    if label != DEFAULT_LABEL:
        out.append(f"          label: {label}")
    if mode != DEFAULT_MODE:
        out.append(f"          mode: {mode}")
    if mode == DEFAULT_MODE:
        names = [e for e in re.split(r"[\s,]+", events) if e]
        if set(names) != {DEFAULT_EVENTS}:
            out.append(f"          events: {', '.join(names)}")
        if dependabot != DEFAULT_DEPENDABOT:
            out.append(f"          dependabot: {dependabot}")
    if fallback != DEFAULT_FALLBACK:
        out.append(f"          fallback: {fallback}")
    return "\n".join(out)


class SetupError(Exception):
    """Why `homefield adopt --setup` cannot generate a routing pull request;
    its text is what the user sees."""


def write_lines(path, lines):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def apply_edits(lines, spans):
    """The file text after every (start, end, replacement) span, applied from
    the bottom up so the spans' line indexes stay valid. Refuses overlapping
    spans rather than splicing them: two kinds of edit reaching for the same
    line is a planner bug, not something to merge."""
    by_start = sorted(spans)
    for first, second in zip(by_start, by_start[1:]):
        if first[1] > second[0]:
            raise SetupError(f"the planner produced overlapping edits at lines {first[1]} and {second[0] + 1}")
    out = list(lines)
    for start, end, repl in sorted(spans, key=lambda s: s[0], reverse=True):
        out[start:end] = repl
    return out


def guard_step_lines(lines):
    """Indexes of the `uses:` lines of any routing-guard step (any owner, any
    ref), skipping block-scalar text and comments: the same lines guards()
    looks at."""
    text = block_scalar_lines(lines)
    found = set()
    for at, line in enumerate(lines):
        if at in text or line.lstrip().startswith("#"):
            continue
        m = USES.match(line)
        if m and STEP_MARKER in scalar(m.group(3)):
            found.add(at)
    return found


def run_script_lines(lines):
    """Indexes of the text of `run: |` scripts. A `key:` line inside one is
    script text rather than a cache step's option, so setup leaves it alone;
    the block under `restore-keys: |` is the option itself and stays editable.
    """
    return block_scalar_lines(lines, ("run",))


def guard_jobs_edit(lines, at, entries):
    """(start, end, replacement) that makes the `jobs:` list of the
    routing-guard step whose `uses:` is on line index `at` hold exactly
    `entries`, or None when the step has no `with:` or `jobs:` this rewrite
    can keep. A `jobs: |` block keeps its own entry indentation; an inline
    `jobs: a.yml:x` becomes the block form, which is what adopt reads."""
    start, end = step_bounds(lines, at)
    m = USES.match(lines[at])
    key_indent = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
    i, at_with = start, None
    while i < end:
        km = KEY.match(lines[i])
        here = len(km.group(1)) + (len(km.group(2)) if km.group(2) else 0) if km else -1
        if km and km.group(3) == "with" and here == key_indent:
            at_with = i
            break
        i += 1
    if at_with is None or scalar(lines[at_with].split(":", 1)[1]):
        return None  # no with:, or `with: {…}` on one line
    child = jobs_at = rest = None
    i = at_with + 1
    while i < end:
        if is_blank(lines[i]):
            i += 1
            continue
        ind = indent_of(lines[i])
        if ind <= key_indent:
            break
        if child is None:
            child = ind
        km = KEY.match(lines[i])
        if ind == child and km and km.group(3) == "jobs":
            jobs_at, rest = i, km.group(4)
            break
        i += 1
    if jobs_at is None:
        return None
    if re.match(r"^[|>][+-]?\d*\s*(#.*)?$", rest):
        entry_indent = next(
            (indent_of(lines[k]) for k in range(jobs_at + 1, end) if not is_blank(lines[k]) and indent_of(lines[k]) > child),
            child + 2,
        )
        last = k = jobs_at + 1
        while k < end and (is_blank(lines[k]) or indent_of(lines[k]) > child):
            if not is_blank(lines[k]):
                last = k
            k += 1
        return (jobs_at, last + 1, [lines[jobs_at]] + [" " * entry_indent + e for e in entries])
    if scalar(rest):
        return (jobs_at, jobs_at + 1, [" " * child + "jobs: |"] + [" " * (child + 2) + e for e in entries])
    return None  # a jobs: list continued on following lines in another form


def routing_workflow(label, jobs, events, dependabot, fallback, mode=DEFAULT_MODE):
    """The workflow `adopt --setup` creates when the repository has no guard:
    one job, on every pull request, that checks out and runs the guard. The
    job itself stays on a GitHub-hosted runner: it is the check, not a
    routed job."""
    return "\n".join(
        [
            f"# Checks the routing to the local HomeField runner ({GUIDE_URL}).",
            "# Created by `homefield adopt --setup`.",
            "name: HomeField routing",
            "on:",
            "  pull_request:",
            "",
            "jobs:",
            "  routing:",
            "    runs-on: ubuntu-latest",
            "    steps:",
            "      - uses: actions/checkout@v5",
            guard_snippet(label, jobs, events, dependabot, fallback, mode),
            "",
        ]
    )


def check_guard_options(row, label, events, dependabot, fallback, mode):
    """Refuse a setup run whose flags disagree with the guard already in the
    repository: setup only lists jobs, it does not re-route on another label
    or with another fallback. A guard on another architecture is refused too,
    as plain adopt refuses it: there is no flag for it, the VM is arm64. In
    simple mode events and dependabot do not apply, so they are not compared."""
    where, _status, glabel, _blocks, _warns, gevents, gdependabot, gfallback, garc, gmode, _jobs = row
    if garc != DEFAULT_ARCH:
        raise SetupError(
            f"the routing-guard step at {where} uses arch {garc}, but this VM is {DEFAULT_ARCH}: "
            "a guard for another architecture routes its jobs to a runner this Mac does not have (docs/adopting.md, step 3)"
        )
    pairs = [("label", glabel, label), ("fallback", gfallback, fallback), ("mode", gmode, mode)]
    if mode != "simple":
        pairs += [("events", gevents, events), ("dependabot", gdependabot, dependabot)]
    for opt, got, want in pairs:
        if opt_words(got) != opt_words(want):
            if opt == "mode":
                fix = "run without --guards" if want == "guards" else "pass --guards"
            else:
                fix = f"pass --{opt} {got}"
            raise SetupError(
                f"the routing-guard step at {where} uses {opt} {got}, but this run asks for {want}: setup does not change a guard's options; "
                f"{fix}, or edit the guard (docs/adopting.md, step 3)"
            )


def routable_jobs(info, expression, accept_switch=False):
    """The jobs of one workflow that setup would route: not a reusable
    workflow call, no always-false `if:`, and a runs-on that already carries
    the expression or asks for a single GitHub-hosted image today — except a
    job that runs the guard, which keeps the runner it was given.
    accept_switch widens "carries the expression" to any deliberate opt-in
    built on the CI_RUNNER switch, so a setup run in simple mode sees the
    jobs a repository routed with the canonical expression before it."""
    out = []
    for job in info["jobs"]:
        if job["uses"] or (job["if"] and condition(job["if"][1]) == "false") or not job["runs_on"]:
            continue
        value = scalar(job["runs_on"][1])
        if value == expression or (accept_switch and OPTED_IN.match(value)):
            out.append(job)
            continue
        if any(job["start"] < g < job["end"] for g in info["guards"]):
            continue
        if HOSTED_RUNS.match(value):
            out.append(job)
    return out


def release_key(text):
    """A release tag as a comparable tuple: v0.10.1 sorts after v0.9.0."""
    return tuple(int(p) for p in text.lstrip("v").split("."))


def mode_release_problem(mode):
    """Why `mode` cannot be written yet, or "" when it can: a simple-mode
    guard step only checks as written once the release it pins carries
    --mode, and the step setup writes or keeps pins this copy's release
    (ACTION) unless the repository's own guard already carries another one.
    The threshold is MODE_RELEASE, overridable for the test suites."""
    if mode != "simple":
        return ""
    threshold = os.environ.get("HOMEFIELD_MODE_RELEASE") or MODE_RELEASE
    if not re.fullmatch(r"v\d+\.\d+\.\d+", threshold):
        return f"HOMEFIELD_MODE_RELEASE is not a vX.Y.Z release: {threshold!r}"
    if release_key(RELEASE) >= release_key(threshold):
        return ""
    return (
        f"simple mode writes a guard step pinned to {ACTION}, and the action at"
        f" that release has no mode input: its check would fail the workflows"
        f" this writes. The release carrying simple mode ({MODE_RELEASE}) is not"
        " cut yet; pass --guards, or cut the release first"
    )


def setup_plan(directory, out, expression, label, events, dependabot, fallback, only, mode=DEFAULT_MODE):
    """Stage the `homefield adopt --setup` rewrite of the workflows in DIR into
    OUT: every job of a workflow that runs on pull requests that today asks
    for a GitHub-hosted image gets the expression for `mode` (with a comment
    pointing at docs/adopting.md), the `runner.os`-only cache keys of the
    routed files get `${{ runner.arch }}`, and the routing guard lists exactly
    the routed jobs — its `jobs:` block updated where a usable guard exists,
    otherwise `.github/workflows/homefield-routing.yml` created. OUT keeps
    every file, changed or not, so routing_guard.py can check the result
    before anything is sent. `only`, when not empty, is the set of file:job
    entries to route instead of all of them. Returns (routed, written), where
    written names the files that differ or are new."""
    files = {}
    for name in workflow_files(directory):
        lines = read_lines(os.path.join(directory, name))
        files[name] = {
            "lines": lines,
            "events": parse_triggers(lines),
            "jobs": parse_jobs(lines),
            "guards": guard_step_lines(lines),
            "scripts": run_script_lines(lines),
        }
    rows = list(guards(directory))
    usable = [row for row in rows if row[1] == "ok"]
    sources = [row for row in rows if row[1] == "source"]
    if len(usable) > 1:
        raise SetupError("there is more than one routing-guard step that runs on pull requests; route the jobs by hand (docs/adopting.md, step 3)")
    if sources:
        # A guard this copy does not recognize would make plain adopt refuse
        # the merged tree, so setup refuses here instead of adding a second
        # guard next to it.
        raise SetupError(
            "; ".join(reason for row in sources for reason in row[3])
            + " setup does not change a guard step it cannot recognize; pin or remove that step, then run again"
        )
    if usable:
        check_guard_options(usable[0], label, events, dependabot, fallback, mode)
    problem = mode_release_problem(mode)
    if problem:
        raise SetupError(problem)

    routed = []
    edits = {}
    accept_switch = mode == "simple"

    def edit(name, span):
        edits.setdefault(name, []).append(span)

    for name in sorted(files):
        info = files[name]
        if re.search(r"[\s,]", name):
            # The guard lists jobs as file:job in a text list split on spaces
            # and commas, so a job of such a file can never be listed — it
            # must stay hosted (that is also why adopt --jobs refuses it).
            if routable_jobs(info, expression, accept_switch):
                print(
                    f"setup: {name}: its jobs are not routed: the file name has a space or comma, which a guard jobs: list cannot hold (docs/adopting.md, step 1)",
                    file=sys.stderr,
                )
            continue
        pr_file = "pull_request" in info["events"]
        for job in routable_jobs(info, expression, accept_switch):
            key = f"{name}:{job['id']}"
            value = scalar(job["runs_on"][1])
            if value == expression or (accept_switch and OPTED_IN.match(value)):
                # Already opted in: the guard's list is exact, so this job
                # stays listed whatever --jobs asks for and whichever events
                # its workflow runs on, and its line keeps the shape (and any
                # comment) its author wrote.
                routed.append(key)
                continue
            if not pr_file or (only and key not in only):
                continue
            routed.append(key)
            line = job["runs_on"][0]
            indent = " " * indent_of(info["lines"][line - 1])
            edit(name, (line - 1, line, [
                f"{indent}# Routed to the local HomeField runner ({GUIDE_URL})",
                f"{indent}runs-on: {expression}",
            ]))
    routed = sorted(dict.fromkeys(routed))
    if only:
        missing = sorted(set(only) - set(routed))
        if missing:
            raise SetupError(
                "nothing to route: " + ", ".join(missing)
                + " cannot be routed — it is not a job of a workflow that runs on pull requests carrying"
                " a GitHub-hosted runs-on, or already carrying the expression; no pull request was generated"
            )
    if not routed:
        raise SetupError("nothing to route: no job in a workflow that runs on pull requests carries a GitHub-hosted runs-on (docs/adopting.md, step 1)")

    routed_files = {key.split(":", 1)[0] for key in routed}
    for hit in cache_keys(directory):
        name, _, rest = hit.partition(":")
        if name not in routed_files:
            continue
        at = int(rest.split(":", 1)[0]) - 1
        info = files[name]
        if at in info["scripts"]:
            continue  # key-like text inside a run: script is not a cache step
        old = info["lines"][at]
        new = re.sub(r"\$\{\{\s*runner\.os\s*\}\}", "${{ runner.os }}-${{ runner.arch }}", old, count=1)
        if new != old:
            edit(name, (at, at + 1, [new]))

    guard_new = None
    if usable:
        where = usable[0][0]
        gfile, _, gline = where.rpartition(":")
        span = guard_jobs_edit(files[gfile]["lines"], int(gline) - 1, routed)
        if span is None:
            raise SetupError(f"the routing-guard step at {where} does not have a jobs: list setup can rewrite; edit its jobs: list by hand (docs/adopting.md, step 3)")
        if files[gfile]["lines"][span[0]:span[1]] != list(span[2]):
            edit(gfile, span)
    else:
        guard_new = SETUP_FILE
        if guard_new in files:
            raise SetupError(f".github/workflows/{guard_new} exists but has no routing-guard step; route by hand (docs/adopting.md, step 3)")

    if not edits and guard_new is None:
        raise SetupError("nothing to route: every job that could route already carries the expression, and the guard already lists it")

    os.makedirs(out, exist_ok=True)
    for name in sorted(files):
        if name in edits:
            write_lines(os.path.join(out, name), apply_edits(files[name]["lines"], edits[name]))
        else:
            shutil.copyfile(os.path.join(directory, name), os.path.join(out, name))
    written = sorted(edits)
    if guard_new:
        write_lines(os.path.join(out, guard_new), routing_workflow(label, routed, events, dependabot, fallback, mode).splitlines())
        written.append(guard_new)
    return routed, written


def clean(value):
    """A value of the GitHub API as one printable field: the names of jobs and
    runs are set by whoever wrote the workflow and are printed to a terminal,
    so control characters (an escape sequence, SEP itself) go."""
    if value is None:
        return ""
    return "".join(ch if ch.isprintable() else "?" for ch in str(value))


def json_documents(text):
    """Every JSON value in text, one after another: what `gh api --paginate`
    prints is one object per page."""
    decoder = json.JSONDecoder()
    at = 0
    out = []
    while True:
        while at < len(text) and text[at].isspace():
            at += 1
        if at >= len(text):
            return out
        value, at = decoder.raw_decode(text, at)
        out.append(value)


def verify_run(text):
    """The run to re-run: the newest one that is not the routing guard's own
    workflow (hosted by design, so re-running it proves nothing and always
    ends in a hosted warning). Rows are newest first, as gh prints them; a row
    without workflowName (an older gh) is a candidate as before."""
    runs = json.loads(text)
    if not isinstance(runs, list):
        raise ValueError("not a list of runs")
    guard_skipped = False
    for run in runs:
        if not isinstance(run.get("databaseId"), int):
            raise ValueError("a run without a databaseId")
        if run.get("workflowName") == GUARD_WORKFLOW_NAME:
            guard_skipped = True
            continue
        row = SEP.join(clean(run.get(key)) for key in ("databaseId", "status", "url", "displayTitle"))
        return ("1" if guard_skipped else "") + SEP + row
    if runs:
        # Every row was the guard's own workflow.
        return "guard-only" + SEP + SEP.join(clean(runs[0].get(key)) for key in ("databaseId", "status", "url", "displayTitle"))
    return None


def verify_attempt(text):
    attempt = json.loads(text).get("run_attempt")
    if not isinstance(attempt, int) or isinstance(attempt, bool):
        raise ValueError("a run without a run_attempt")
    return attempt


def verify_status(text):
    status = json.loads(text).get("status")
    if not isinstance(status, str) or not status:
        raise ValueError("a run without a status")
    return clean(status)


def verify_jobs(text, after):
    rows = []
    for page in json_documents(text):
        if not isinstance(page, dict) or not isinstance(page.get("jobs"), list):
            raise ValueError("not the jobs of a run")
        for job in page["jobs"]:
            attempt = job.get("run_attempt", 1)
            if not isinstance(attempt, int) or attempt <= after:
                continue
            labels = ",".join(clean(label) for label in job.get("labels") or [])
            fields = [clean(job.get(key)) for key in ("name", "status", "conclusion", "runner_name")]
            rows.append(SEP.join([*fields, labels]))
    return rows


def b64url_encode(data: bytes) -> str:
    """Encode bytes to base64url string without trailing '=' padding."""
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def mint_jwt(app_id: int, key_pem: bytes) -> str:
    """Mint an RS256 JWT for GitHub App authentication using openssl."""
    if b"-----BEGIN" not in key_pem or b"PRIVATE KEY-----" not in key_pem:
        raise ValueError(
            "private key does not appear to be a valid PEM private key "
            "(must contain -----BEGIN ... PRIVATE KEY-----)"
        )
    now = int(time.time())
    header = {"alg": "RS256", "typ": "JWT"}
    payload = {
        "iss": app_id,
        "iat": now - 60,
        "exp": now + 540,
    }
    header_b64 = b64url_encode(json.dumps(header, separators=(",", ":")).encode("utf-8"))
    payload_b64 = b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signing_input = f"{header_b64}.{payload_b64}".encode("ascii")

    tf_name = None
    try:
        with tempfile.NamedTemporaryFile(mode="wb", prefix="hf-appkey-", delete=False) as tf:
            tf_name = tf.name
            tf.write(key_pem)

        os.chmod(tf_name, 0o600)
        proc = subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", tf_name],
            input=signing_input,
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            err = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"openssl failed to sign JWT with private key: {err}")
        sig_b64 = b64url_encode(proc.stdout)
        return f"{header_b64}.{payload_b64}.{sig_b64}"
    finally:
        # The write can fail after the file exists (delete=False): the finally
        # is entered before the with, so a failed write is cleaned up too.
        if tf_name is not None:
            try:
                os.remove(tf_name)
            except OSError:
                pass


def default_api_url() -> str:
    """The REST API base for HOMEFIELD_GITHUB_HOST, the way gh maps a GitHub
    host: api.github.com for github.com, api.<host> for a *.ghe.com
    data-residency subdomain, and <host>/api/v3 for GitHub Enterprise Server.
    The value must be a bare hostname, the same rule bin/lib/github.sh's
    github_host applies (no scheme, no path). GITHUB_API_URL, when set,
    overrides this entirely (it always has)."""
    host = os.environ.get("HOMEFIELD_GITHUB_HOST", "github.com").strip()
    # A hostname starts and ends with a letter or digit and has no '..': the
    # same rule bin/lib/github.sh's github_host applies. A leading '-' could
    # reach a command line as an option, and '..' is not a hostname.
    if (
        not host
        or ".." in host
        or not re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9_.-]*[A-Za-z0-9])?", host)
    ):
        raise SystemExit(
            f"adopt.py: HOMEFIELD_GITHUB_HOST must be a hostname (letters, digits, '.', '-', '_'), got: {os.environ.get('HOMEFIELD_GITHUB_HOST', '')}"
        )
    if host == "github.com":
        return "https://api.github.com"
    if host.endswith(".ghe.com"):
        return f"https://api.{host}"
    return f"https://{host}/api/v3"


def fetch_installation_token(app_id: int, repo: str, key_pem: bytes) -> str:
    """Mint a GitHub App installation token for the given owner/repo."""
    if "/" not in repo:
        raise ValueError(f"invalid repository format (expected owner/repo): {repo}")
    owner, repo_name = repo.split("/", 1)
    jwt_token = mint_jwt(app_id, key_pem)

    api_url = os.environ.get("GITHUB_API_URL") or default_api_url()
    api_url = api_url.rstrip("/")
    headers = {
        "Authorization": f"Bearer {jwt_token}",
        "Accept": "application/vnd.github+json",
        "User-Agent": "homefield-adopt",
    }

    installation_id = None
    repo_url = f"{api_url}/repos/{owner}/{repo_name}/installation"
    req = urllib.request.Request(repo_url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            installation_id = data.get("id")
    except urllib.error.HTTPError as e:
        if e.code == 404:
            org_url = f"{api_url}/orgs/{owner}/installation"
            org_req = urllib.request.Request(org_url, headers=headers, method="GET")
            try:
                with urllib.request.urlopen(org_req, timeout=30) as org_resp:
                    org_data = json.loads(org_resp.read().decode("utf-8"))
                    installation_id = org_data.get("id")
            except urllib.error.HTTPError as org_e:
                if org_e.code == 404:
                    raise RuntimeError(
                        f"GitHub App (ID {app_id}) is not installed on {owner}/{repo_name} or organization {owner}. "
                        "Install the App on the repository or organization first."
                    ) from None
                body = org_e.read().decode("utf-8", errors="replace").strip()
                raise RuntimeError(
                    f"GitHub API error fetching org installation ({org_e.code}): {body}"
                ) from None
            except urllib.error.URLError as org_u:
                raise RuntimeError(f"failed to connect to GitHub API ({api_url}): {org_u.reason}") from None
        elif e.code == 401:
            raise RuntimeError(
                f"GitHub App authentication failed (HTTP 401): verify that App ID {app_id} and the private key match."
            ) from None
        else:
            body = e.read().decode("utf-8", errors="replace").strip()
            raise RuntimeError(
                f"GitHub API error fetching repository installation ({e.code}): {body}"
            ) from None
    except urllib.error.URLError as e:
        raise RuntimeError(f"failed to connect to GitHub API ({api_url}): {e.reason}") from None

    if not installation_id:
        raise RuntimeError(f"could not determine installation ID for App {app_id} on {repo}")

    token_url = f"{api_url}/app/installations/{installation_id}/access_tokens"
    token_req = urllib.request.Request(
        token_url,
        data=b"{}",
        headers={
            **headers,
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(token_req, timeout=30) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            token = data.get("token")
            if not token:
                raise RuntimeError("GitHub API response did not contain an access token")
            return token
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace").strip()
        raise RuntimeError(
            f"GitHub API error minting installation token ({e.code}): {body}"
        ) from None
    except urllib.error.URLError as e:
        raise RuntimeError(f"failed to connect to GitHub API ({api_url}): {e.reason}") from None


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("guards").add_argument("dir")
    sub.add_parser("cache-keys").add_argument("dir")
    p = sub.add_parser("guard-snippet")
    p.add_argument("--label", default=DEFAULT_LABEL)
    p.add_argument("--events", default=DEFAULT_EVENTS)
    p.add_argument("--dependabot", default=DEFAULT_DEPENDABOT)
    p.add_argument("--fallback", default=DEFAULT_FALLBACK)
    p.add_argument("--mode", default=DEFAULT_MODE)
    p.add_argument("--jobs", default="")
    s = sub.add_parser("setup")
    s.add_argument("dir")
    s.add_argument("out")
    s.add_argument("--expression", required=True)
    s.add_argument("--label", default=DEFAULT_LABEL)
    s.add_argument("--events", default=DEFAULT_EVENTS)
    s.add_argument("--dependabot", default=DEFAULT_DEPENDABOT)
    s.add_argument("--fallback", default=DEFAULT_FALLBACK)
    s.add_argument("--mode", default=DEFAULT_MODE)
    s.add_argument("--jobs", default="")
    c = sub.add_parser("contents-payload")
    c.add_argument("file")
    c.add_argument("sha")
    c.add_argument("message")
    c.add_argument("branch")
    sub.add_parser("guide-url")
    sub.add_parser("quote").add_argument("text")
    sub.add_parser("verify-run")
    sub.add_parser("verify-attempt")
    sub.add_parser("verify-status")
    sub.add_parser("verify-jobs").add_argument("attempt", type=int)
    p_app = sub.add_parser("app-token")
    p_app.add_argument("--app-id", type=int, required=True)
    p_app.add_argument("--repo", required=True)
    p_app.add_argument("--key-file", default=None)
    args = ap.parse_args()

    if args.cmd in ("guards", "cache-keys", "setup") and not os.path.isdir(args.dir):
        print(f"adopt.py: not a directory: {args.dir}", file=sys.stderr)
        return 1

    if args.cmd == "guards":
        for where, status, label, blocks, warns, events, dependabot, fallback, arch, mode, jobs in guards(args.dir):
            joined = [";".join(t.replace(";", ",") for t in texts) or "-" for texts in (blocks, warns)]
            print("\t".join([where, status, label, *joined, events, dependabot, fallback, arch, mode, " ".join(jobs)]))
    elif args.cmd == "cache-keys":
        for hit in cache_keys(args.dir):
            print(hit)
    elif args.cmd == "guard-snippet":
        if args.mode not in ("guards", "simple"):
            print(f"adopt.py: mode: {args.mode!r} must be guards or simple", file=sys.stderr)
            return 1
        if args.mode == "simple" and (args.events != DEFAULT_EVENTS or args.dependabot != DEFAULT_DEPENDABOT):
            print("adopt.py: events and dependabot have no effect in simple mode, which routes every event", file=sys.stderr)
            return 1
        problem = mode_release_problem(args.mode)
        if problem:
            print(f"adopt.py: {problem}", file=sys.stderr)
            return 1
        print(guard_snippet(args.label, [j for j in re.split(r"[\s,]+", args.jobs) if j], args.events, args.dependabot, args.fallback, args.mode))
    elif args.cmd == "setup":
        if args.mode not in ("guards", "simple"):
            print(f"adopt.py: mode: {args.mode!r} must be guards or simple", file=sys.stderr)
            return 1
        if args.mode == "simple" and (args.events != DEFAULT_EVENTS or args.dependabot != DEFAULT_DEPENDABOT):
            print("adopt.py: events and dependabot have no effect in simple mode, which routes every event", file=sys.stderr)
            return 1
        try:
            routed, written = setup_plan(
                args.dir,
                args.out,
                args.expression,
                args.label,
                args.events,
                args.dependabot,
                args.fallback,
                {j for j in re.split(r"[\s,]+", args.jobs) if j},
                args.mode,
            )
        except SetupError as err:
            print(err, file=sys.stderr)
            return 1
        for key in routed:
            print(f"ROUTED\t{key}")
        for name in written:
            print(f"FILE\t{name}")
    elif args.cmd == "guide-url":
        print(GUIDE_URL)
    elif args.cmd == "contents-payload":
        with open(args.file, "rb") as fh:
            body = {
                "message": args.message,
                "content": base64.b64encode(fh.read()).decode("ascii"),
                "branch": args.branch,
            }
        if args.sha != "none":
            body["sha"] = args.sha
        print(json.dumps(body))
    elif args.cmd in ("verify-run", "verify-attempt", "verify-status", "verify-jobs"):
        try:
            text = sys.stdin.read()
            if args.cmd == "verify-run":
                row = verify_run(text)
                if row is not None:
                    print(row)
            elif args.cmd == "verify-attempt":
                print(verify_attempt(text))
            elif args.cmd == "verify-status":
                print(verify_status(text))
            else:
                for row in verify_jobs(text, args.attempt):
                    print(row)
        except (ValueError, AttributeError) as err:
            print(f"adopt.py: {args.cmd}: {err}", file=sys.stderr)
            return 1
    elif args.cmd == "app-token":
        if args.key_file:
            if "BEGIN" in args.key_file and "KEY" in args.key_file:
                print("adopt.py: app-token: --key-file must be a file path, not key material", file=sys.stderr)
                return 1
            if not os.path.isfile(args.key_file):
                print(f"adopt.py: app-token: key file not found: {args.key_file}", file=sys.stderr)
                return 1
            with open(args.key_file, "rb") as fh:
                key_pem = fh.read()
        else:
            key_pem = sys.stdin.buffer.read()

        try:
            token = fetch_installation_token(args.app_id, args.repo, key_pem)
            print(token)
        except (RuntimeError, ValueError, OSError) as err:
            print(f"adopt.py: app-token: {err}", file=sys.stderr)
            return 1
    else:
        print(urllib.parse.quote(args.text, safe=""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
