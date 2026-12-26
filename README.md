# HomeField

<p align="center">
  <img src="docs/assets/homefield-banner.png" alt="HomeField: run pull-request CI on your own Mac, in an isolated VM, with a hosted fallback" width="840">
</p>

<p align="center">
  <a href="https://github.com/i2Dev-com/homefield/actions/workflows/ci.yml"><img src="https://github.com/i2Dev-com/homefield/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="License: MIT"></a>
  <a href="#requirements-and-limitations"><img src="https://img.shields.io/badge/platform-macOS%20Apple%20Silicon-lightgrey?logo=apple" alt="Platform: macOS on Apple Silicon"></a>
  <a href="https://lima-vm.io"><img src="https://img.shields.io/badge/VM-Lima%20%E2%89%A5%202.3-4e9a06" alt="VM: Lima 2.3 or later"></a>
  <a href="https://docs.github.com/en/actions"><img src="https://img.shields.io/badge/GitHub%20Actions-self--hosted%20runner-2088FF?logo=githubactions&amp;logoColor=white" alt="GitHub Actions self-hosted runner"></a>
</p>

Run selected pull-request jobs from GitHub Actions on a self-hosted runner in
an isolated VM on your Mac, instead of on GitHub-hosted runners. GitHub stays
where CI is triggered, where logs live and where checks report; only the
machine that executes the chosen jobs changes. If the runner is off, you flip
one repository variable and everything runs hosted again.

**The problems it solves:**

- **Minute billing.** Hosted runners bill every job rounded up to a whole
  minute, so repositories with many short pull-request jobs exhaust their
  included minutes on the floors alone; on your Mac those jobs are free.
- **Isolation.** GitHub's own self-hosted runner on a Mac runs jobs as your
  user, with your files, SSH keys and credentials in reach. HomeField runs
  them in a Lima VM with no host data mounts and no reach to the Mac, and
  proves that boundary from inside the guest before anything runs.
- **Opt-in, with a fallback.** A repository joins by merging one routing pull
  request and carries a `runs-on` expression that falls back to
  `ubuntu-latest` whenever the runner is off — pushes, Dependabot and fork
  pull requests stay hosted by default. One variable (`CI_RUNNER`) is the off
  switch, per repository.
- **A guard, not trust.** A GitHub Action fails CI unless every job that can
  reach the runner uses the one reviewed expression, so a widened `runs-on`
  cannot quietly route to your Mac.

It has three parts: **an isolated runner VM** ([`vm/`](vm)), **a one-command
setup** ([`install.sh`](install.sh) → `bin/homefield`), and **a routing
guard** ([`routing-guard`](routing-guard/action.yml)).

## Quick start

**You need:** an Apple Silicon Mac that stays awake while you want routed jobs
to run (a sleeping Mac takes no jobs; they queue, and GitHub fails them after
24 hours), about 5 GiB of memory and a 60 GiB disk for the VM, and **private**
repositories — a public one is refused. An organization's runner group needs
the GitHub Team plan (on Free, use `--group Default` and read
[Requirements](#requirements-and-limitations) first). The full list, including
the `gh` scopes: [getting-started.md](docs/getting-started.md).

On such a Mac, in a terminal, with the URL of your organization (or, for a
personal account or a single repository, `https://github.com/<owner>/<repo>`):

```bash
curl -fsSL https://raw.githubusercontent.com/i2Dev-com/homefield/v0.6.2/install.sh | bash -s -- --url https://github.com/<org>
```

It asks a few questions and does the rest:

Or, once the tap is published, with Homebrew — it verifies the release tarball's
SHA256, so the formula is a trustwin over the one-liner, and `brew upgrade` is
the update path for the host tool (the VM upgrade stays `homefield upgrade`):

```bash
brew tap i2Dev-com/homefield && brew install i2Dev-com/homefield/homefield
```

The fully qualified name is Homebrew's per-item trust: installing it trusts
exactly this formula and nothing else. The short `brew install homefield` works
too once the formula is trusted (after this install, or with
`brew trust --formula i2Dev-com/homefield/homefield`). The tap is live at
[i2Dev-com/homebrew-homefield](https://github.com/i2Dev-com/homebrew-homefield):
it ships the formula from the release tarball, and the formula's url, version
and sha256 are updated by the release automation for every release.

For `install.sh` installs, `homefield update` automates updating the host tool
and every idle VM in one step:

- `homefield update --check` reports whether a newer release is available without
  changing anything.
- `homefield update` applies patch releases automatically after confirming every
  running target VM is idle (failing closed if a job is running or cannot be
  asked), upgrades each VM, and verifies with `homefield diagnose`. Minor/major
  bumps are refused unless `--allow-minor` is passed (they may change the
  routing expression; read [CHANGELOG.md](CHANGELOG.md) first).
- Git checkouts (`git pull`) and Homebrew installs (`brew upgrade homefield` +
  `homefield upgrade`) are refused by `homefield update`.
- On any `upgrade`, `diagnose`, or interruption failure after swapping the host
  tool, `homefield update` restores the previous host tool copy, re-provisions
  the VMs the run already upgraded back to the previous release, and
  re-verifies with `homefield diagnose`.
- `update` never interleaves with the sleep/wake watcher or the demand scaler:
  it stands down while a watcher run is live or a fleet watch tick holds the
  scale lock, and holds that lock for the whole apply (releasing it on every
  exit, failures included). After swapping the host tool it reloads the loaded
  `com.homefield.route-watcher` and `com.homefield.webhook` LaunchAgents, so
  the daemons run the new code instead of the tree they started from.
- Stopped VMs are never started by `update`: they are skipped (their upgrade
  waits until they run again), so a scale-to-zero dark or manually stopped VM
  is not woken for a tool update. `homefield status` and `homefield diagnose`
  say when a VM is behind this Mac's version. With
  `HOMEFIELD_AUTO_UPDATE=patch`, `update --auto` upgrades such a VM once it is
  up and idle ([runbook](docs/runbook.md#maintenance)); otherwise run
  `homefield upgrade --instance <name>`.
- For scheduled checks or opt-in auto-updates, `homefield update --schedule install`
  installs a macOS LaunchAgent (`com.homefield.update`, every
  `HOMEFIELD_UPDATE_INTERVAL` seconds, default `21600` = 6h) running
  `homefield update --auto` (`HOMEFIELD_AUTO_UPDATE` defaults to `off` in the CLI
  and `notify` when installing the schedule; set `HOMEFIELD_AUTO_UPDATE=patch`
  to auto-apply patch bumps while idle, and `HOMEFIELD_AUTO_UPDATE_MINOR=1` to
  also allow minor/major bumps). Busy VMs and un-opted minor bumps skip cleanly
  until the next cycle, and a skipped run does not count as a check: the next
  LaunchAgent run retries instead of waiting out the whole interval. The
  interval gate tolerates launchd's `StartInterval` jitter (a fire slightly
  inside the interval still checks, so jitter does not skip every other
  cycle). Use `--schedule status` / `--schedule remove` to inspect
  or uninstall it.

1. **Homebrew and `gh` login.** Missing Lima or `gh`, or a logged-out `gh`:
   one question each (the `brew` commands it will run; the `gh auth login`
   scopes), then it carries on.
2. **The runner.** `setup` creates the VM, checks its isolation, provisions
   it, creates the `homefield-ci` runner group (organizations), registers the
   runner and waits until GitHub shows it online.
3. **The routing pull request.** It offers to open one for your first
   repository. Nothing is opened on GitHub unless you say yes.
4. **Merge it.** The only step that is yours; its body lists the jobs it
   routes. `setup` waits, then adds the repository to the runner group and
   switches it to the local runner (`CI_RUNNER=local`).

From then on the routed jobs of that repository's pull requests run on your
Mac. The detail behind each step — account types, preflight, tokens,
troubleshooting — is in [getting-started.md](docs/getting-started.md). Try it
first with a one-PR demo workflow: [docs/demo.md](docs/demo.md).

**Later:**

- **Another repository:** `homefield adopt --setup --wait --repo <owner>/<repo>`
  opens its routing pull request, waits for your merge, then switches it on.
- **Another runner** (jobs queue behind each other): `homefield setup
  --instance homefield-2 --url ...` on the same Mac, or the same one-liner on
  another Mac ([runbook: More runners](docs/runbook.md#more-runners)).
- **Leaving:** `homefield route hosted --repo <owner>/<repo>` per repository,
  then `homefield uninstall`.

## How routing works

`runs-on` is evaluated before any step runs, so no action can choose a job's
runner, and a separate "choose the runner" job would itself be billed a full
minute on every run. So each routed job carries the routing expression
inline:

```yaml
runs-on: ${{ vars.CI_RUNNER == 'local' && github.event_name == 'pull_request' && github.actor != 'dependabot[bot]' && !startsWith(github.head_ref, 'dependabot/') && github.event.pull_request.head.repo.full_name == github.repository && fromJSON('["self-hosted","linux","arm64","homefield-ci"]') || 'ubuntu-latest' }}
```

It sends the job to the local runner only when the repository variable
`CI_RUNNER` is `local`, the event is a pull request, the author is not
Dependabot and the branch is not from a fork; otherwise to `ubuntu-latest`.
That is the guarded expression — the default. A repository whose every
contributor you trust with the Mac routes with the simple one instead, the
one-clause expression `homefield adopt --setup` writes without `--guards`:

```yaml
runs-on: ${{ vars.CI_RUNNER == 'local' && 'homefield-ci' || 'ubuntu-latest' }}
```

It has no event, Dependabot or fork clause: every event routes, and the
switch is the only guardrail — also the off button (`homefield route
hosted`). It is for a private repository where being able to open a pull
request already means being trusted with the Mac. The guard accepts either
shape, and a repository may mix them. The routed events, Dependabot and the
hosted fallback image are options of the action, and the expression changes
with them ([routing options](docs/adopting.md#routing-options)).
`routing-guard` keeps every copy identical and every guard in place:

```yaml
      - uses: i2Dev-com/homefield/routing-guard@v0.6.2
        with:
          jobs: |
            ci.yml:lint
            ci.yml:test
```

It also fails on any other `runs-on` that could reach the runner (a bare
`self-hosted`, a label list, a runner group), because GitHub hands a job to
any runner whose labels are a superset of the request, on workflow syntax
it cannot read, and on any job it read no `runs-on` for — a job the check
cannot vouch for fails rather than passing silently
([adopting, step 2](docs/adopting.md#2-route-them)). The
bypasses of this contract found so far — and what each consumer does — are
documented in [the routing guard's contract and past
bypasses](docs/security.md).

## Requirements and limitations

- **Apple Silicon Mac, arm64 jobs.** The VM runs arm64 Linux, with x86-64
  binaries and `linux/amd64` containers translated by Apple's Rosetta:
  `docker run --platform linux/amd64` works as the VM ships, while
  `docker buildx build --platform linux/amd64` needs the `buildx-rosetta`
  preset first ([runbook: Building amd64
  images](docs/runbook.md#building-amd64-images)). Cache keys need
  `runner.arch` ([adopting, step 4](docs/adopting.md#4-fix-cache-keys)).
- **gh ≥ 2.81.** The tool's own GitHub calls use `gh auth status --json hosts`
  (added in gh 2.81.0) and `gh api --jq` (the registration-token fetch);
  `homefield preflight` checks the version and names `brew upgrade gh` when
  the installed gh is older (`preflight` can also pre-fetch the Lima VM image
  into Lima's cache before `install`).
- **Private repositories only.** A pull request runs the workflow files from
  its own branch, so anyone who can open one can change its `runs-on`. See
  [Security model](#security-model).
- **One job at a time per runner**, across every repository using it; others
  queue. For more at once, add runners
  ([runbook: More runners](docs/runbook.md#more-runners));
  [#14](https://github.com/i2Dev-com/homefield/issues/14) tracks several in
  one VM.
- **Only while the Mac is up.** Routed jobs wait while the Mac sleeps or the
  VM is stopped; GitHub fails them after 24 hours. `homefield route hosted`
  is the recovery path
  ([runbook: Switching](docs/runbook.md#switching-per-repository)), and the
  automatic fallback with `--auto-route` covers VM stop/start and the Mac's
  sleep and wake (or login). Its agent also keeps the Mac from going to sleep
  when idle while a job runs; closing the lid still loses the job
  ([runbook: The automatic hosted fallback](docs/runbook.md#the-automatic-hosted-fallback-stopstart)).
- **One busy VM queues the rest.** When every VM on the Mac is running a job
  and queued jobs keep waiting, the demand scaler boots a spare VM with the
  same routing label and stops it again after an idle cooldown
  ([runbook: The demand scaler](docs/runbook.md#the-demand-scaler-queued-jobs-behind-a-busy-fleet)).
- **Organizations and plans.** A custom runner group needs Team or
  Enterprise; on Free, `--group Default` admits every repository in the
  organization. A personal account has no account-wide runner: each
  repository needs its own registration, and until #14 lands, its own VM
  ([runbook: Runner group](docs/runbook.md#runner-group)).
- **Less software than `ubuntu-latest`.** Add what your jobs need with
  `--preset`, `--packages` or a hook
  ([runbook: Adding tools](docs/runbook.md#adding-tools)).

## Security model

The VM is the boundary. Jobs run pull-request code, so the Mac's files and
credentials are not reachable from inside: no host data mounts, no SSH-agent
forwarding and no host SSH keys, and `bin/homefield` refuses to continue if it
finds any. The one expected mount is Apple's Rosetta runtime
([#21](https://github.com/i2Dev-com/homefield/issues/21)): with Rosetta
enabled, Lima shares the translator read-only into the guest as
`vz-rosetta on /mnt/lima-rosetta` — Apple's two runtime files, nothing of
yours, and writes into it fail. The isolation probe knows that exact line and
still refuses every other host mount.
Inside the guest, jobs are root-equivalent, as on a hosted runner.

**The network is partly isolated.** Jobs can reach the internet and your LAN;
`vm/lima.yaml` asks Lima to stop mapping `host.lima.internal` onto your
loopback. On Lima ≥ 2.3.0 (the minimum,
[#18](https://github.com/i2Dev-com/homefield/issues/18)) nothing bound to the
Mac's loopback is reachable through it, and install and upgrade prove which
state a VM is in from inside the guest. `*`-bound services and the LAN stay
reachable through the Mac's LAN address — don't run anything on the Mac
hosting the runner that the repositories using it shouldn't be able to reach.

By default the routing expression keeps pushes, Dependabot and fork pull
requests on hosted runners; `pull_request_target` cannot be routed. The fork
rule is defence in depth: what keeps strangers off the runner is that only
private repositories can reach it. Registration tokens reach the VM on stdin,
never on a command line. The full table: [runbook: Trust
boundary](docs/runbook.md#trust-boundary); the guard's contract and its past
bypasses: [docs/security.md](docs/security.md); the code-level security
invariant map and independent-audit call: [docs/security-audit.md](docs/security-audit.md).

## Cost

GitHub-hosted runners bill every job rounded up to a whole minute (Linux
x64 $0.006/min, arm64 $0.005/min), after the plan's included minutes (2,000 a
month on Free, 3,000 on Pro and Team). Self-hosted runner usage is free. So
this pays off for repositories that exhaust their included minutes with many
short pull-request jobs, where the per-job minute floor dominates. It does not
help a repository that stays within them, and it costs the Mac's resources
while the VM runs (it holds its configured memory, 5 GiB by default).

GitHub announced a per-minute platform charge for self-hosted runners on
private repositories for March 2026, then postponed it indefinitely. Check
[GitHub's Actions billing](https://docs.github.com/en/billing/concepts/product-billing/github-actions)
for the current terms. See [docs/cost.md](docs/cost.md) for the rate table,
break-even math and `tools/cost.py` savings calculator.

## Alternatives

HomeField sits in a specific gap in the [self-hosted runner landscape](https://github.com/jonico/awesome-runners): turning an existing Apple Silicon Mac into an isolated Linux runner with **zero cloud spend**, **empirically verified VM isolation**, **a workflow-enforced routing guard**, and **an explicit one-variable switch back to GitHub-hosted runners** (`CI_RUNNER` / `homefield route hosted`) when the Mac is asleep or offline.

### How HomeField compares

| Feature / Question | **HomeField** (`i2Dev-com/homefield`) | **Stock Runner / Local Mac Apps** (raw `actions/runner`, [Codemany](https://codemany.com/features/single-use-runners)) | **Bare-Metal / SSH Linux CLIs** ([Flinner/gh-runnerctl](https://github.com/Flinner/gh-runnerctl)) | **Docker-Container Runners** ([myoung34](https://github.com/myoung34/docker-github-actions-runner), [zoomies](https://github.com/eyupio/zoomies)) | **macOS VM Runners** ([Tart](https://tart.run) / [Cirrus Runners](https://cirrus-runners.app)) | **Cloud / K8s Autoscalers** ([ARC](https://github.com/actions/actions-runner-controller), [runs-on](https://github.com/runs-on/runs-on), [garm](https://github.com/cloudbase/garm)) |
|---|---|---|---|---|---|---|
| **Free & open-source (zero ongoing fees)?** | ✅ (MIT; \$0 on your Mac) | ✅ Stock / ❌ Codemany (\$20/mo per 2 machines) | ✅ (OSS; \$0 on your Linux host) | ✅ (OSS; host compute cost) | ✅ Tart CLI / ❌ Cirrus (paid) | ❌ (ongoing cloud VM/cluster spend; some require a paid license) |
| **VM-isolated from macOS host files & loopback?** | ✅ (Lima `vz` VM; zero host mounts + host loopback blocked & probed from guest) | ❌ (runs as your macOS user on Mac; Codemany VM mode is Linux KVM only) | ❌ (user-level Linux process, no VM boundary) | ❌ (shared container kernel; often privileged `DinD`) | ✅ (Apple `Virtualization.framework` VM) | ✅ (dedicated cloud VM or K8s pod) |
| **Offline / hosted-runner fallback switch?** | ✅ (explicit `CI_RUNNER` / `homefield route hosted` switch + re-runs queued jobs; automatic switch on `stop`/`start` with `--auto-route` in [#286](https://github.com/i2Dev-com/homefield/issues/286), and on sleep/wake/login via the route-watcher LaunchAgent in [#290](https://github.com/i2Dev-com/homefield/issues/290)) | ❌ (jobs queue while Mac sleeps and fail after 24h) | ❌ (jobs queue when host is offline) | ❌ (jobs queue when container/host is down) | ❌ (requires always-on Mac host or paid pool) | ❌ (requires always-on cloud control plane) |
| **Workflow `runs-on` guard against unreviewed widening?** | ✅ (`routing-guard` Action fails CI on unreviewed `runs-on`; `adopt` refuses public repos) | ❌ (any PR editing `.github/workflows` can target `self-hosted`) | ❌ | ❌ | ❌ | ❌ (runner-group scoping only) |
| **Keeps fork PRs & Dependabot off the local runner?** | ✅ (in `--guards` mode / default guarded expression; `adopt --setup` defaults to simple mode) | ❌ | ❌ | ❌ | ❌ | ❌ |
| **Zero PAT inside the runner (`stdin`-only registration)?** | ✅ (1-hour registration token piped on `stdin`, never on `cmdline` or env) | ✅ (manual token or Codemany single-use JIT config) | ✅ (short-lived token piped over SSH `stdin`) | ❌ in `myoung34` (PAT in env) / ✅ in `zoomies` (JIT) | ✅ (GitHub App / JIT token) | ✅ (GitHub App / short-lived JIT config) |
| **Apple Silicon `arm64` + `x86-64` (`amd64`) containers?** | ✅ (native `linux/arm64` + Apple Rosetta & `buildx-rosetta` preset) | ✅ (native host arch) | ✅ (native Linux `x64` / `arm64`) | ✅ (native arch or slower QEMU emulation) | ✅ (native macOS & Linux `arm64` VMs) | ✅ (native `x64` and `arm64` cloud instances) |
| **1-command setup, repo PR onboarding & fleet CLI?** | ✅ (`setup`, `adopt --setup`, `fleet`, `diagnose`, `report`, `tools/cost.py`; or Homebrew: `brew install i2Dev-com/homefield/homefield`) | ❌ Stock (manual) / ✅ Codemany (GUI app) | ✅ (declarative TOML + `converge` CLI) | ❌ (manual `docker run` / Compose / Helm) | ❌ Tart (manual CLI) / ✅ Cirrus (GitHub App) | ❌ (Terraform / CloudFormation / Helm + cloud IAM) |
| **Scheduled idle-gated self-update with rollback?** | ✅ (`homefield update --schedule`) | ❌ | ❌ | ❌ | ❌ | ❌ |
| **Single-job ephemeral registration mode?** | ✅ (optional `--ephemeral` + `homefield re-register --watch`) | ❌ Stock / ✅ Codemany (single-use per job) | ❌ (persistent runners) | ✅ (optional ephemeral container) | ✅ (ephemeral VM clone per job) | ✅ (ephemeral pod or cloud VM per job) |
| **Automated disk & Docker cleanup?** | ✅ (daily `homefield-cleanup` timer: >24h Docker objects, >7d workspaces; opt-in per-job hook: `--job-cleanup` wipes stopped containers, `_work` build state and `/tmp` after every job, caches kept warm) | ❌ Stock / ✅ Codemany (wipes runner folder per job) | ❌ | ✅ (when running ephemeral containers) | ✅ (VM snapshot discarded after job) | ✅ (pod/VM terminated after job) |
| **Fresh VM / root-disk reset after every single job?** | ✅ (opt-in `--ephemeral --reset-vm`: each re-register clones a fresh APFS VM from a stopped base VM, so every job starts from a clean root disk — packages and hooks survive in the image, Docker caches do not; without it the VM is re-registered once per token and then a fresh VM is required — `--reset-vm` is the way to keep going, per-job hook `--job-cleanup`) | ❌ on macOS (Codemany KVM VM per job is Linux only) | ❌ | ❌ (container recreated, shared host kernel) | ✅ (clones a fresh VM snapshot per job) | ✅ (VM autoscalers destroy instance per job) |
| **Webhook-driven elastic autoscaling (`0 → N`)?** | ✅ (tick-driven `0 → N` through the always-on route watcher — `fleet watch` boots a spare VM when queued jobs wait longer than a threshold behind a busy fleet, and with the opt-in `HOMEFIELD_SCALE_ZERO=1` stops the fleet's idle VMs when dark and wakes them on queued or hosted-runner demand — [#291](https://github.com/i2Dev-com/homefield/issues/291), [#305](https://github.com/i2Dev-com/homefield/issues/305); the webhook receiver ships opt-in: a cloudflared tunnel delivers `workflow_job` events to a loopback receiver that rings the same scaler, cutting a dark VM's wake from one tick interval to seconds — [#309](https://github.com/i2Dev-com/homefield/issues/309)) | ❌ Stock / ✅ Codemany | ❌ (fixed pools by design) | ❌ `myoung34` / ✅ `zoomies` | ❌ Tart / ✅ Cirrus Runners | ✅ (scales `0 → N` cloud VMs/pods from `workflow_job` webhooks) |
| **Native macOS / Xcode / iOS & Windows jobs?** | ❌ (Ubuntu 24.04 Linux guest by design — Lima virtualizes Linux only, and host macOS jobs would break isolation; a macOS-guest exploration is tracked in [#306](https://github.com/i2Dev-com/homefield/issues/306)) | ✅ (runs directly on macOS host) | ❌ (Linux only) | ✅ (Linux / Windows containers) | ✅ (native macOS/Xcode VMs on Apple Silicon) | ✅ (Linux, Windows, and EC2 macOS dedicated hosts) |
| **Direct Linux host installer (without macOS / Lima)?** | ❌ (tracked in [#231](https://github.com/i2Dev-com/homefield/issues/231); `vm/provision.sh` runs on Ubuntu `arm64`) | ✅ (Linux & macOS) | ✅ (built for Linux / SSH hosts) | ✅ (any Docker host) | ❌ (Apple Silicon macOS only) | ✅ (cloud / K8s Linux nodes) |
| **Multiple concurrent jobs inside a single VM?** | ❌ (1 job/VM by design today — scale horizontally by adding VMs: `--instance`, `fleet`, or the `fleet watch` demand scaler; multiple runners per VM is tracked in [#14](https://github.com/i2Dev-com/homefield/issues/14), where a spike showed it works and the install work is scoped) | ✅ (multiple runners per machine) | ✅ (multiple runners per host) | ✅ (multiple containers per host) | ✅ (multiple VMs per Mac) | ✅ (high cluster concurrency) |
| **GitHub Enterprise Server (GHES) support?** | ⚠️ partial ([#287](https://github.com/i2Dev-com/homefield/issues/287)): install, register, start/stop, diagnose and `route local` work on any GitHub host (`--url`'s, or `HOMEFIELD_GITHUB_HOST`); `route hosted` and the hosted fallback also work on a GHE.com data-residency host (its hosted Linux and Windows runners serve the fallback's labels), but not on a GHES host, which has no hosted runners to fall back to | ✅ Stock / ❌ Codemany (`github.com` only) | ✅ | ✅ (supported in most) | ✅ | ✅ |

*(For local workflow iteration without pushing to GitHub at all, see **[act](https://github.com/nektos/act)** — useful for testing workflow changes locally, though it does not report pull-request check statuses.)*

## Documentation

| Document | What it covers |
|---|---|
| [docs/getting-started.md](docs/getting-started.md) | The first install in detail: the one-liner, `setup`, account types, preflight, tokens, troubleshooting |
| [docs/demo.md](docs/demo.md) | Try HomeField in 5 minutes: one-PR demo workflow to prove the runner and guard before routing real CI |
| [docs/adopting.md](docs/adopting.md) | Routing a repository: the seven steps, the guard, `adopt` and its pull request |
| [docs/runbook.md](docs/runbook.md) | Operating it: setup, runner group, switching, failure modes, maintenance, moving, removal |
| [docs/security.md](docs/security.md) | The routing guard's contract, and the bypasses found and fixed so far |
| [docs/security-audit.md](docs/security-audit.md) | Code-level invariant map, GitHub hardening alignment, and researcher audit invitation |
| [docs/tap.md](docs/tap.md) | The Homebrew tap: the formula template, the release automation and the `TAP_TOKEN` secret |
| [docs/cli.md](docs/cli.md) | Every command, option, exit code and environment variable — for scripts and AI agents |
| [docs/cost.md](docs/cost.md) | Hosted runner rates, break-even math and the `tools/cost.py` savings calculator |
| [CHANGELOG.md](CHANGELOG.md) | What each release changed, and how to upgrade |

## For AI agents

This is a CLI-driven tool, and its docs are written to be driven without a
human in the loop:

- `homefield --help` is the one-line-per-command overview; `homefield help
  <command>` (or `<command> --help`) prints one command's options; `homefield
  help` is the full reference. [docs/cli.md](docs/cli.md) is the
  machine-oriented reference: commands, options, exit codes, the
  non-interactive environment variables (`HOMEFIELD_YES=1` answers prompts;
  `HOMEFIELD_INSTANCE` names a VM; `HOMEFIELD_GH_TIMEOUT` bounds GitHub
  calls) and the `--json` output shapes.
- `homefield diagnose --json` is the one read-only health check to run first;
  it exits 0 when every VM is healthy and names the fixing command for each
  problem it finds.

## Versioning

Releases are exact semver tags (`v0.1.0`, `v0.2.1`, `v0.3.0`), and a tag is
never moved (backed by the `refs/tags/v*` ruleset in
[`.github/rulesets/protect-release-tags.json`](.github/rulesets/protect-release-tags.json),
which blocks tag deletion, updates, and non-fast-forward moves). Pin an exact
tag, such as `routing-guard@v0.3.0`, or a full 40-character commit SHA
(`uses: i2Dev-com/homefield/routing-guard@<40-char-sha> # v0.6.2`) — a commit
SHA binds your workflow cryptographically to one tree without depending on
upstream tag rules, and Dependabot's `github-actions` ecosystem updates either
form for you. There is no floating major tag to follow.

While the version is 0.x, a change that makes a previously passing workflow
fail, such as a new guard in the expression, bumps the minor version
(0.1 to 0.2), because every consumer has to update its inline copies at the
same time. Compatible changes bump the patch. [`CHANGELOG.md`](CHANGELOG.md)
says how to upgrade. Merged changes wait on `main`, listed under *Unreleased*
in the changelog, until a release is cut, so the docs on `main` can run ahead
of the latest tag.

## Contributing, security, license

Contributions are welcome: the checks to run before a pull request (the test
suites, `shellcheck`, `actionlint`) are listed in
[`CONTRIBUTING.md`](CONTRIBUTING.md); `bash tests/run-suites.sh` runs them all
the way CI does, in a bounded worker pool (`TEST_CONCURRENCY` overrides the
pool size; the default is the machine's CPU count, capped at 8). Report
security issues privately, as described in [`SECURITY.md`](SECURITY.md), which
also lists the known limitations. Licensed under the [MIT License](LICENSE).