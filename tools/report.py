#!/usr/bin/env python3
"""Queue wait, duration and minutes of the jobs in some repositories, local
runner against GitHub-hosted. Run it through `bin/homefield report`.

Everything comes from the GitHub API (via `gh`), one day of runs at a time:
the runs endpoint returns at most 1,000 results for a filtered query, which a
busy repository can pass in a month. Jobs are fetched with filter=all, so a
re-run's earlier attempts count too.

A job is *local* if the routing label is among the labels it asked for, and
*hosted* if a GitHub-hosted runner picked it up. Skipped jobs are not counted.
Jobs that finished without starting (cancelled while queued) and jobs queued
or running at the time of the report are reported separately, not as runs:
the first are what a stopped VM leaves behind. Matrix jobs keep their full
names, so each combination is its own row.

Minutes are each job's duration rounded up to a whole minute, times GitHub's
multiplier for the OS (Linux 1, Windows 2, macOS 10). For hosted jobs that is
the billed figure (a rough one: larger runners have their own rates). For
local jobs it is what they would have cost.

HOMEFIELD_REPORT_FIXTURE=<file.json> reads {"owner/repo": [run, ...]} instead
of calling GitHub; tests/report.sh uses it. The fixture carries the fields the
API gives: runs are objects with their jobs under "jobs", and every job has a
name and a created_at. Anything else is refused with a message, not a
traceback. HOMEFIELD_REPORT_TODAY=<YYYY-MM-DD> pins "today" for the default
window, so a test does not read the host's clock.
"""

import argparse
import datetime as dt
import json
import math
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

TIME_FORMAT = "%Y-%m-%dT%H:%M:%SZ"
SLOW_QUEUE_SECONDS = 5 * 60

RUN_FIELDS = (
    "{id, path, event, created_at, branch: .head_branch,"
    " actor: .actor.login, head_repo: .head_repository.full_name}"
)
JOB_FIELDS = (
    "{id, name, status, conclusion, created_at, started_at, completed_at,"
    " runner_name, labels}"
)


def die(message):
    print(f"homefield report: {message}", file=sys.stderr)
    sys.exit(1)


class FatalError(Exception):
    """A fetch failure in a worker thread. die only kills the thread it runs
    in (sys.exit is a thread-local exception), and one message per failing
    worker floods stderr while the remaining queued fetches still run: the
    workers raise this instead, and the main thread turns the first one into
    the single die message."""


def worker_die(message):
    raise FatalError(message)


def gh_host_arg(die=die):
    """gh's --hostname for HOMEFIELD_GITHUB_HOST, empty for github.com: the
    report must reach the host the runner is registered at, not gh's ambient
    GH_HOST (#329). The same rule bin/lib/github.sh's github_host applies:
    a bare hostname, letters/digits/'.'/'-'/'_' only."""
    host = os.environ.get("HOMEFIELD_GITHUB_HOST", "").strip()
    if not host:
        return []
    # A hostname starts and ends with a letter or digit and has no '..' (the
    # rule bin/lib/github.sh's github_host applies): a leading '-' could
    # reach gh's argv as an option, and '..' is not a hostname.
    if ".." in host or not re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9_.-]*[A-Za-z0-9])?", host):
        die(f"HOMEFIELD_GITHUB_HOST must be a hostname (letters, digits, '.', '-', '_'), got: {host}")
    return ["--hostname", host]


def gh_lines(path, jq, die=die):
    """JSON objects, one per line of `gh api --paginate PATH --jq JQ`."""
    result = subprocess.run(
        ["gh", "api", "--paginate", path, "--jq", jq, *gh_host_arg(die)],
        capture_output=True,
        text=True,
        stdin=subprocess.DEVNULL,
        check=False,
    )
    if result.returncode != 0:
        # A failed lookup must not read as "no jobs".
        die(f"gh api {path} failed: {result.stderr.strip()}")
    return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]


def days(first, last):
    day = first
    while day <= last:
        yield day
        day += dt.timedelta(days=1)


def fixture_runs(repo, fixture, die=die):
    """The fixture's runs for repo, in the shape the live API guarantees:
    runs are objects with their jobs in a list, and every job carries a name
    and a created_at. Anything else is refused with a message, not a
    traceback."""
    try:
        with open(fixture, encoding="utf-8") as handle:
            data = json.load(handle)
    except OSError as err:
        die(f"could not read the fixture {fixture}: {err.strerror or err}")
    except UnicodeDecodeError as err:
        die(f"the fixture {fixture} is not UTF-8 text: {err}")
    except json.JSONDecodeError as err:
        die(f"the fixture {fixture} is not valid JSON: {err}")
    if not isinstance(data, dict):
        die(f"the fixture {fixture} is not an object keyed by repository")
    if repo not in data:
        die(f"the fixture {fixture} has no entry for {repo}")
    for run in data[repo]:
        if not isinstance(run, dict):
            die(f"the fixture {fixture} has a run in {repo} that is not an object")
        jobs = run.get("jobs") or []
        if not isinstance(jobs, list):
            die(f"the fixture {fixture} has a jobs value that is not a list in {repo} (run {run.get('id')})")
        for job in jobs:
            if not isinstance(job, dict):
                die(f"the fixture {fixture} has a job that is not an object in {repo} (run {run.get('id')})")
            for field in ("name", "created_at"):
                if not job.get(field):
                    die(f"the fixture {fixture} has a job without {field} in {repo} (run {run.get('id')})")
            for field in ("created_at", "started_at", "completed_at"):
                value = job.get(field)
                if value:
                    try:
                        dt.datetime.strptime(value, TIME_FORMAT)
                    except ValueError:
                        die(
                            f"the fixture {fixture} has a job with a {field} that is not"
                            f" {TIME_FORMAT} in {repo} (job {job.get('id')}, run {run.get('id')}):"
                            f" {value!r}"
                        )
    return data[repo]


def fetch_repo(repo, first, last, fixture=None, die=die):
    """Runs of the repository created from `first` to `last` (dates,
    inclusive), each with its jobs under "jobs"."""
    if fixture is None:
        fixture = os.environ.get("HOMEFIELD_REPORT_FIXTURE")
    if fixture:
        return fixture_runs(repo, fixture, die=die)

    def runs_of(day):
        span = f"{day}T00:00:00Z..{day}T23:59:59Z"
        return gh_lines(
            f"repos/{repo}/actions/runs?per_page=100&created={span}",
            f".workflow_runs[] | {RUN_FIELDS}",
            die=worker_die,
        )

    def with_jobs(run):
        run["jobs"] = gh_lines(
            f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100&filter=all",
            f".jobs[] | {JOB_FIELDS}",
            die=worker_die,
        )
        return run

    with ThreadPoolExecutor(max_workers=8) as pool:
        try:
            # Submitted one by one, so a failure can cancel the fetches that
            # have not started yet: pool.map would keep every queued day
            # running behind the first failure.
            day_futures = [pool.submit(runs_of, day) for day in days(first, last)]
            runs = [run for f in day_futures for run in f.result()]
            print(f"{repo}: {len(runs)} runs, fetching jobs...", file=sys.stderr)
            return list(pool.map(with_jobs, runs))
        except FatalError as exc:
            for f in day_futures:
                f.cancel()
            raise


def parse_time(value):
    return dt.datetime.strptime(value, TIME_FORMAT) if value else None


def percentile(sorted_values, fraction):
    """Nearest-rank percentile of an ascending list."""
    if not sorted_values:
        return None
    rank = max(1, math.ceil(fraction * len(sorted_values)))
    return sorted_values[rank - 1]


def wait_stats(sorted_waits):
    """The queue-wait figures shared by rows and totals, from an ascending
    list — one definition, so a total can never disagree with its rows."""
    return {
        "wait_p50": percentile(sorted_waits, 0.5),
        "wait_p95": percentile(sorted_waits, 0.95),
        "wait_max": sorted_waits[-1] if sorted_waits else None,
        "wait_over_5m": sum(1 for wait in sorted_waits if wait > SLOW_QUEUE_SECONDS),
    }


# Labels of GitHub's standard hosted images (ubuntu-latest, macos-15, windows-2025, ...).
HOSTED_IMAGES = ("ubuntu-", "macos-", "windows-")


def multiplier(labels):
    joined = " ".join(labels).lower()
    if "macos" in joined:
        return 10
    if "windows" in joined:
        return 2
    return 1


def classify(job, label):
    """"local", "hosted", "skipped" (not counted) or "other"."""
    labels = [item.lower() for item in job.get("labels") or []]
    runner = job.get("runner_name") or ""
    # A skipped job keeps the labels it asked for, so this comes first.
    if job.get("conclusion") == "skipped":
        return "skipped"
    if label in labels:
        return "local"
    if not runner:
        # Not skipped, yet no runner: queued now, or cancelled before one was
        # assigned. Any other conclusion without a runner never ran. A name is
        # all there is to go on, so it is hosted only when it asks for one of
        # GitHub's standard images; a group or custom labels (a larger runner,
        # or a self-hosted pool that leaves out `self-hosted`) are not counted.
        if job.get("status") == "completed" and job.get("conclusion") != "cancelled":
            return "skipped"
        if "self-hosted" not in labels and any(item.startswith(HOSTED_IMAGES) for item in labels):
            return "hosted"
        return "other"
    if runner.startswith(("GitHub Actions", "GitHub-hosted", "Hosted Compute Agent")):
        return "hosted"
    return "other"


def aggregate(runs_by_repo, label):
    """Rows keyed by (repo, workflow, job, where), and per-repo PR counts."""
    rows = {}
    prs = {}
    for repo, runs in runs_by_repo.items():
        seen = set()
        for run in runs:
            # The runs API leaves pull_requests empty for most runs, so a PR is
            # counted as a head branch that had a pull_request run.
            if run.get("event") == "pull_request" and run.get("branch"):
                seen.add(run["branch"])
            workflow = os.path.basename(run.get("path") or "") or "?"
            for job in run.get("jobs") or []:
                where = classify(job, label)
                if where in ("skipped", "other"):
                    continue
                key = (repo, workflow, job["name"], where)
                row = rows.setdefault(
                    key,
                    {"jobs": 0, "unstarted": 0, "pending": 0, "waits": [], "seconds": 0,
                     "minutes": 0, "failed": 0, "cancelled": 0},
                )
                if job.get("status") != "completed":
                    # Queued or running now: not a result yet.
                    row["pending"] += 1
                    continue
                started = parse_time(job.get("started_at"))
                completed = parse_time(job.get("completed_at"))
                if started is None or completed is None:
                    # Finished without ever starting: cancelled while queued.
                    row["unstarted"] += 1
                    continue
                queued = parse_time(job["created_at"])
                seconds = max(0, int((completed - started).total_seconds()))
                row["jobs"] += 1
                row["waits"].append(max(0, int((started - queued).total_seconds())))
                row["seconds"] += seconds
                row["minutes"] += math.ceil(seconds / 60) * multiplier(job.get("labels") or [])
                if job.get("conclusion") == "cancelled":
                    row["cancelled"] += 1
                elif job.get("conclusion") not in ("success", "neutral"):
                    row["failed"] += 1
        prs[repo] = len(seen)
    for row in rows.values():
        row["waits"].sort()
    return rows, prs


def duration(seconds):
    if seconds is None:
        return "-"
    minutes, rest = divmod(int(seconds), 60)
    return f"{minutes}m{rest:02d}s" if minutes else f"{rest}s"


def summarise(row):
    return {
        "jobs": row["jobs"],
        "unstarted": row["unstarted"],
        "pending": row["pending"],
        **wait_stats(row["waits"]),
        "avg_seconds": row["seconds"] / row["jobs"] if row["jobs"] else None,
        "minutes": row["minutes"],
        "failed": row["failed"],
        "cancelled": row["cancelled"],
    }


def as_data(rows, prs):
    """Rows plus a per-repo, per-where total, as plain data."""
    out = {"jobs": [], "totals": []}
    totals = {}
    for (repo, workflow, job, where), row in sorted(rows.items()):
        out["jobs"].append({"repo": repo, "workflow": workflow, "job": job,
                            "where": where, **summarise(row)})
        total = totals.setdefault((repo, where), {"jobs": 0, "minutes": 0, "waits": [],
                                                  "unstarted": 0, "pending": 0, "failed": 0, "cancelled": 0})
        total["jobs"] += row["jobs"]
        total["minutes"] += row["minutes"]
        total["waits"].extend(row["waits"])
        total["unstarted"] += row["unstarted"]
        total["pending"] += row["pending"]
        total["failed"] += row["failed"]
        total["cancelled"] += row["cancelled"]
    for (repo, where), total in sorted(totals.items()):
        count = prs.get(repo, 0)
        out["totals"].append({
            "repo": repo, "where": where, "jobs": total["jobs"],
            "minutes": total["minutes"], "unstarted": total["unstarted"],
            "pending": total["pending"],
            "failed": total["failed"], "cancelled": total["cancelled"],
            "pull_requests": count,
            "minutes_per_pr": round(total["minutes"] / count, 1) if count else None,
            **wait_stats(sorted(total["waits"])),
        })
    return out


def render(data, first, last, label):
    lines = [
        f"Jobs from {first} to {last} (UTC), label {label}",
        "",
        (
            f"{'repo':<8} {'workflow / job':<50} {'where':<6} {'jobs':>5} {'wait p50':>9} "
            f"{'p95':>8} {'max':>8} {'>5m':>4} {'avg run':>8} {'minutes':>8} {'failed':>6} {'cancel':>6}"
        ),
    ]
    for item in data["jobs"]:
        name = f"{item['workflow']} / {item['job']}"
        lines.append(
            f"{item['repo'].split('/')[-1]:<8} {name[:50]:<50} {item['where']:<6} "
            f"{item['jobs']:>5} {duration(item['wait_p50']):>9} "
            f"{duration(item['wait_p95']):>8} {duration(item['wait_max']):>8} "
            f"{item['wait_over_5m']:>4} {duration(item['avg_seconds']):>8} "
            f"{item['minutes']:>8} {item['failed']:>6} {item['cancelled']:>6}"
        )
    lines += ["", "Totals", ""]
    for item in data["totals"]:
        per_pr = "" if item["minutes_per_pr"] is None else f", {item['minutes_per_pr']} min per PR"
        never = f", {item['unstarted']} cancelled before starting" if item["unstarted"] else ""
        never += f", {item['pending']} queued or running now" if item["pending"] else ""
        lines.append(
            f"  {item['repo']} {item['where']}: {item['jobs']} jobs, {item['minutes']} min"
            f"{per_pr}, queue p50 {duration(item['wait_p50'])} / p95 {duration(item['wait_p95'])}"
            f" / max {duration(item['wait_max'])}, {item['wait_over_5m']} over 5 min,"
            f" {item['failed']} failed, {item['cancelled']} cancelled{never}"
        )
    prs = {(item["repo"], item["pull_requests"]) for item in data["totals"]}
    lines += [
        "",
        "PRs per repository: "
        + ", ".join(f"{repo} {count}" for repo, count in sorted(prs))
        + " (distinct head branches with a pull_request run in the window).",
        "Minutes are job durations rounded up per job; for local jobs, what they would have billed.",
    ]
    return "\n".join(lines)


def parse_date(value, die=die):
    try:
        return dt.date.fromisoformat(value)
    except ValueError:
        die(f"not a date (YYYY-MM-DD): {value}")


def main(argv=None):
    parser = argparse.ArgumentParser(prog="homefield report", description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", action="append", default=[], required=True)
    parser.add_argument("--since")
    parser.add_argument("--until")
    parser.add_argument("--label", default="homefield-ci")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    today = dt.datetime.now(dt.timezone.utc).date()
    # HOMEFIELD_REPORT_TODAY pins "today" (tests/report.sh uses it): the
    # default window is month to date, and a test that reads the host's clock
    # can straddle UTC midnight against this one.
    pinned = os.environ.get("HOMEFIELD_REPORT_TODAY")
    if pinned:
        today = parse_date(pinned)
    first = parse_date(args.since) if args.since else today.replace(day=1)
    last = parse_date(args.until) if args.until else today
    if first > last:
        die(f"--since {first} is after --until {last}")
    label = args.label.lower()
    if not re.fullmatch(r"[A-Za-z0-9._-]+", label):
        die("--label must be one label")
    for repo in args.repo:
        if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo):
            die(f"--repo must be <owner>/<repo>, got: {repo}")

    try:
        runs_by_repo = {repo: fetch_repo(repo, first, last) for repo in args.repo}
    except FatalError as exc:
        die(str(exc))
    rows, prs = aggregate(runs_by_repo, label)
    data = as_data(rows, prs)
    if args.json:
        print(json.dumps({"since": str(first), "until": str(last), "label": label, **data}, indent=2))
    else:
        print(render(data, first, last, label))


if __name__ == "__main__":
    main()
