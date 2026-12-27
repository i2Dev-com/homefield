# Contributing

Thanks for helping. Issues and pull requests are welcome; for anything larger
than a fix, open an issue first so we can agree on the approach.

## Before you open a pull request

```bash
bash routing-guard/tests/run.sh    # routing guard fixtures
bash tests/label-rule.sh           # label rule, provision.sh and routing-guard agree
bash tests/release-refs.sh         # every version declaration matches tools/adopt.py RELEASE
bash tests/extra-packages.sh       # RUNNER_EXTRA_PACKAGES validation
bash tests/runner-url.sh           # RUNNER_URL validation
bash tests/memwatch.sh             # memory sampler (needs bash >= 4.2 and GNU timeout to run)
bash tests/workspace-owner.sh      # the job-started hook that gives `_work` back to `runner`
bash tests/loopback-probe.sh       # the #18 host-loopback probe: closed, open and unknown verdicts
bash tests/provision-recovery.sh   # provision.sh restarts a runner it stopped, when it fails
bash tests/uninstall.sh            # `bin/homefield uninstall` gives the service back when removal fails
bash tests/reset.sh                # `bin/homefield reset`: rolls back an install, guards the runner-group delete, `--remove-tool`
bash tests/instances.sh            # every VM on this Mac by default: discovery, per-VM runs, uninstall/reset refusals
bash tests/status.sh               # `bin/homefield status` reports on when the runner's settings can't be read, and whether GitHub lists the runner
bash tests/diagnose.sh             # `bin/homefield diagnose [--json]`: the read-only report, its problems and fixes
bash tests/memory-summary.sh       # `bin/homefield memory` summary
bash tests/report.sh               # `bin/homefield report`
bash tests/cost.sh                 # `tools/cost.py` monthly cost and savings projection
bash tests/install-sh.sh           # install.sh
bash tests/runner-group.sh         # runner group, wait for online, `version`
bash tests/account-type.sh         # `bin/homefield install`: personal account or organization, --personal / --org
bash tests/setup.sh                # `bin/homefield setup`: the preflight gate, the summary, the next steps, the routing pull request offer
bash tests/adopt.sh                # `bin/homefield adopt`
bash tests/preflight.sh            # `bin/homefield preflight`, the pre-install readiness check
bash tests/preset.sh               # `--preset`: shipped sets, merges, hook copies, refusals
bash tests/guest-scripts.sh        # the vm/guest helpers against fakes
bash tests/help.sh                 # the help surfaces: `--help`, `help`, `help <command>`
bash tests/print-retry.sh          # hf_print: progress prints retry an interrupted write, persistent failures still fail
bash tests/parser-parity.sh        # tools/adopt.py and routing_guard.py read a workflow the same
bash tests/lock.sh                 # the per-Mac locks: owners, take-over, release
bash tests/runner-name.sh          # RUNNER_NAME and RUNNER_GROUP validation
bash tests/start-stop.sh           # `homefield start` and `homefield stop`
bash tests/status-json.sh          # `homefield status --json`
bash tests/suite-isolation.sh      # run-suites.sh fails a suite that touches the LaunchAgents
bash tests/vm-version.sh           # a VM behind this version of HomeField: status and diagnose
bash tests/run-suites.sh           # all of the above in a bounded worker pool, as CI runs them
shellcheck --severity=info bin/homefield install.sh bin/cmd-*.sh bin/lib/*.sh \
  tools/tap-release.sh \
  vm/provision.sh vm/guest/* vm/presets/*/*.sh \
  routing-guard/tests/run.sh tests/*.sh
actionlint
```

CI runs the same (through `tests/run-suites.sh`, which is also the quick way
to run everything locally; `TEST_CONCURRENCY` caps the pool, default the
machine's CPU count at most 8). Changes to `bin/homefield` or `vm/provision.sh` should also be
tried on a throwaway VM (`bin/homefield install --instance <name> ...`), and
the pull request should say what was run and what happened. Never test against
a runner that serves real repositories.

Suites source `tests/lib.sh` for `record`, `summary`, `provision_verdict`,
`has`, `nonzero` and `called`; keep only suite-specific helpers local. Override
a shared helper only when its semantics genuinely differ (workspace-owner's
file-based `has`, preflight's multiline one) — otherwise add or change it once
in `lib.sh`.

A suite must never act on the caller's `HOME` or LaunchAgents: point `HOME` at
a scratch folder and stub `launchctl`. `run-suites.sh` runs each suite with a
throwaway `HOME` and fails one that touches the agents in it, but a suite run
on its own has no such guard.

## Conventions

- **`bin/homefield` and `install.sh` run on the host**, which on a stock Mac is bash 3.2: no
  `mapfile`, no `inherit_errexit`, and `set -e` is off inside `$(...)`, so
  check failures there explicitly. **`vm/provision.sh` runs in the guest**
  (Ubuntu, bash 5) and must stay idempotent: every run is also an upgrade.
- **Tokens never go on a command line**, only on stdin.
- **Anything that stops the runner restores it on failure.**
- **Isolation claims are tested from inside the guest**, not inferred from
  configuration.
- **Documentation follows changes:** a new setting, flag or behaviour
  updates the README or runbook, and `CHANGELOG.md` under *Unreleased*, in
  the same pull request.

## Versioning

A change that makes a previously passing workflow fail (a new guard in the
routing expression, a new default) bumps the minor version while we are in 0.x
([README: Versioning](README.md#versioning)). Say so in the pull request if
yours is one.

## License

By contributing, you agree that your contributions are licensed under the
[MIT License](LICENSE).
