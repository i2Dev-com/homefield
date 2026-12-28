# Changelog

Releases are exact semver tags, such as `v0.1.0`, and a tag is never moved.
Consumers pin an exact tag (`routing-guard@v0.3.0`) or a full commit SHA; see
[Versioning](README.md#versioning).

While the version is 0.x, a change that makes a previously passing workflow
fail, such as a new guard in the routing expression, bumps the minor version
(0.1 to 0.2). Compatible changes bump the patch. Merged changes wait on
`main`, under *Unreleased*, until a release is cut.

## Unreleased

- Fixed: a command no longer stops part-way when a progress line's write is
  interrupted (EINTR) while its output is piped (#386). Progress and warning
  prints in the commands that change things go through one shared emitter
  (`hf_print`) that retries the line; a failure that persists still fails the
  command. Machine output (`status`/`diagnose --json`) is unchanged.
- Fixed: the read-only commands (`status`, `diagnose`, `preflight`, `memory`,
  `version`, `fleet`, `webhook status`, route-watcher status, `help`) no longer
  stop when a report line's write is interrupted (EINTR) while piped (#392).
  Their human-facing lines, and the human report lines `start` and `stop`
  share in `cmd-status.sh`, go through `hf_print`; `--json` and captured
  values are unchanged.
- Fixed: state-changing warnings and `install.sh`'s progress lines no longer
  stop on an interrupted write (EINTR) while piped (#394). The warnings in
  `bin/lib/scaler.sh`, `bin/lib/github.sh`, `bin/lib/state.sh` and
  `bin/lib/launchd.sh` go through `hf_print --stderr`; `install.sh` has its own
  retried `say` helper. Captured values, prompts and `--json` output are
  unchanged.
- Fixed: `start` no longer reports `taking jobs: no` for a runner that connects
  a few seconds after its VM boots (#384). It now waits up to 60 seconds for the
  runner of a VM it had to boot. On an `--auto-route` VM the early answer also
  left repositories on hosted runners until the next start.
- Fixed: an `--ephemeral --reset-vm` VM still starts at login after a reset
  (#381). The reset deletes the VM, which also removed its login entry, so after
  a reboot the runner stayed offline. A VM that has already lost it looks the
  same as one installed with `--no-autostart`, so it is not repaired: run
  `limactl autostart enable <name>` once, and later resets keep it.
- Fixed: a VM that was stopped during an update no longer stays on the old
  version unnoticed (#379). `status` and `diagnose` say when a VM is behind this
  Mac's HomeField version, also under `homefield` in `--json`. With
  `HOMEFIELD_AUTO_UPDATE=patch`, `update --auto` now upgrades such a VM once it
  is up and idle, and the demand scaler does so before it stops one for being
  idle. The VM's runner is offline for the few minutes that takes, and no VM is
  started for it; an `--ephemeral` VM is only reported. A VM last upgraded with v0.6.2 or older counts as behind,
  because those versions kept no record.
- Fixed: scale-to-zero (`HOMEFIELD_SCALE_ZERO=1`) no longer stops an
  `--ephemeral` VM (#377). GitHub removes an ephemeral runner after one day
  offline, and the VM could then not register again. Such a VM now stays up and
  keeps its memory while idle; other VMs still scale to zero, wake, and get
  spares beside it. One the scaler stopped before this update stays down, and
  its log says so: run `bin/homefield start --instance <name>`. If GitHub has removed its runner, run
  `bin/homefield re-register --instance <name>` for a VM installed with
  `--reset-vm`; otherwise `reset` it and install it again.

## v0.6.2 (2026-12-25)

Bumps the patch from v0.6.1, and it is compatible: no new guard, default or
refusal for workflows that pass today. This release does not change the
guard's expression or rules, so consumers can keep their
`routing-guard@v0.6.1` pin. `homefield update` (or a fresh `install.sh`)
moves users to it. It upgrades only the VMs that are running: afterwards, run
`homefield upgrade --instance <name>` for each VM that was stopped (#379).

The headline fixes are for runners that went missing or lost work: a VM the
demand scaler stopped no longer sits dark until GitHub removes its runner
(#368), a Mac no longer goes to sleep when idle in the middle of a job (#371),
and an update no longer rolls back forever because the sleep/wake agent is
missing (#361). New: `--dns` gives a VM its own DNS servers, and `diagnose`
notices a network that filters DNS (#345, #367).

Three behaviours change on a Mac that uses the sleep/wake agent or
scale-to-zero. The Mac stays awake while a job runs, on battery too; a VM the
scaler stopped starts about once every 6 days with no job waiting; and `stop`
on such a VM now keeps it down. The entries below say how each works.

- Added: `install` and `upgrade` take `--dns "<ip> <ip>"`, DNS servers the VM
  asks instead of the Mac's resolver (#345). A VM inherited whatever the
  network's resolver answered, so a router returning "no such name" for a
  public domain failed jobs with nothing pointing at DNS. Off by default,
  because names only the local network knows can stop resolving. Saved in the
  VM and carried to the reset base and to the scaler's spares; `--dns ""` goes
  back. Servers that cannot resolve GitHub are refused and the previous
  setting restored. `diagnose` checks for the fault and reports it as a note
  (`vm.dns` in `--json`), so it never rolls an update back. See the runbook,
  "DNS in the VM". Containers and `docker build` ask the same servers, through
  `dns` in the VM's `daemon.json` (#367): without it, Alpine images still took
  the Mac resolver's "no such name". Other settings in that file, and a `dns`
  of your own, are kept.

- Fixed: a Mac no longer goes to sleep when idle while a VM runs a job, which
  lost the job (#371). The sleep/wake agent (`--auto-route`) keeps it awake, on
  battery too, until the job ends. Closing the lid still puts it to sleep.
  `HOMEFIELD_WATCH_KEEP_AWAKE=0` turns this off, and `diagnose` has a hint for
  a Mac that sleeps when idle with nothing to keep it awake. An installed agent
  starts doing this once `homefield update` or `upgrade --auto-route` restarts
  it.

- Fixed: `reset` and `uninstall` delete a VM that starts at login for good
  (#370). `limactl autostart disable` leaves the launchd job loaded, so launchd
  restarted the VM as it was killed: the delete failed half-way, or reported
  success and the VM came back. The job is now unloaded first, and a delete
  that fails prints commands that work on a half-deleted VM too.

- Fixed: scale-to-zero no longer lets GitHub remove a sleeping VM's runner
  without a word (#368). GitHub drops a runner that has not connected for more
  than 14 days, which a dark VM reached when another Mac took every job. The
  scaler now starts such a VM after 6 days, for one idle cooldown, so its
  runner reconnects. If the runner is already gone, the scaler's log, `status`
  and `diagnose` say so, with the commands to register it again; `status` then
  exits 1 for that stopped VM, where it used to exit 0. `stop` on a VM the
  scaler already stopped now keeps it down. Not covered: a Mac
  asleep or off the whole time, and ephemeral runners (one day).

- Fixed: a VM the demand scaler starts is no longer reported as "could not
  start" when it is up and its runner connects a few seconds later (#372). The
  scaler now goes on to its online wait and routes the flipped repositories
  back, and a spare started that way keeps its idle clock, so the next tick
  does not stop it before it takes a job.

- Fixed: running the test suites on a Mac that uses HomeField no longer
  deletes its sleep/wake agent (#369). `tests/uninstall.sh` ran the real
  uninstall with the caller's `HOME`. `tests/run-suites.sh` now gives every
  suite a throwaway `HOME` and fails one that touches the LaunchAgents in it.
  If you ran the suites before this, `homefield upgrade --instance <name>
  --auto-route` puts the agent back. It reads the agent's settings from your
  shell, so set the `HOMEFIELD_SCALE_*`, `HOMEFIELD_WATCH_*`,
  `HOMEFIELD_STATE_DIR` and `LIMA_HOME` values you installed with first
  (#365).

- Fixed: `install` and `upgrade --auto-route` keep the `HOMEFIELD_SCALE_*` and
  `HOMEFIELD_WATCH_*` settings already saved in the sleep/wake agent when the
  shell does not set them, and print what they kept (#365). They used to go
  back to the defaults silently, in the webhook receiver too. Unsetting a
  variable therefore no longer resets it: set it to nothing instead, as in
  `HOMEFIELD_SCALE_MAX= homefield upgrade --instance <name> --auto-route`.

- Fixed: `provision.sh` stopped by a signal runs its recovery step, as a
  failed run does. It could skip it, leaving a runner it had stopped offline.

- Fixed: the demand scaler creates a spare that carries the primary's
  provisioning hooks (#332). A primary whose `provision.d` holds exactly
  the hooks its recorded presets ship — the same names and the same
  contents, compared by checksum — gets its presets passed to the spare's
  `install` (`--preset`), so the spare runs the same hooks; install records
  the preset names it staged (`presets=` in the instance's state file, set
  by `install` and `upgrade`, cleared when no preset is given), and the
  scaler reads that record and re-passes the presets only when the guest's
  hooks are exactly what those presets currently ship — names and contents
  both, so a user hook, a hook edited in place, a preset that changed since
  the install, or a hook two recorded presets both stage refuses the create
  the way an unexplained hook always has, naming the runbook's manual path
  ("More runners"). A preset that no longer ships refuses too. The
  reset-base path of `upgrade` still does not re-record the presets (the
  hooks it stages come from the reset base, not the presets), so a VM
  upgraded that way is spared only by hand until its next recorded
  `upgrade`.

- Fixed: the scaler's spare-name check compares the name the spare will
  register as (`<LocalHostName>-<instance>`) against GitHub's runner list
  the way GitHub does — ignoring case (#332). A stale registration that
  differs only in letter case previously passed the check and died the
  install after the VM was built; the name is now skipped, and an
  unreadable Mac name (`scutil --get LocalHostName`) refuses the create
  before any VM work.

- Fixed: the scaler's stored `lima.yaml` sizes read through Lima's quoting
  and trailing comments (`memory: "8GiB" # the build VM`) instead of
  refusing the tick (#332).

- Fixed: the scaler's lock no longer treats a recycled pid as a live owner
  (#332). The lock owner is now proven by its command line (a live
  homefield command — the tick, an `update` mid-apply, or the
  `uninstall`/`reset` prune; the lock is all three's), the way the webhook
  receiver already proves its own tick pid file: a pid left behind by a
  killed tick and reused by an unrelated process no longer blocks scaling
  and record writes for that process's lifetime, and the tick releases its
  lock on exit. A narrower owner match would have let a tick steal the
  lock from a live `update` or prune — the interleaving the lock exists to
  prevent (#330).

- Fixed: the tick's own scale-to-zero stops are not woken in the same tick
  (#332). The stop proved each VM idle (no job for the whole cooldown), so
  the wake's demand lookups could only answer nothing and burn GitHub's
  API; the tick now follows its stops' state and skips the wake side when
  the fleet it just darkened has nothing running left. The reconcile's
  dark-line drop for a VM seen Running no longer reads as a failure when
  the VM simply is not dark — the common case.

- Fixed: a wake whose online wait runs out no longer leaves the flipped
  repositories hosted until the next start (#342). The wait is now rounds:
  `HOMEFIELD_WATCH_WAKE_ROUNDS` (default 2) polls of up to
  `HOMEFIELD_WATCH_WAKE_WAIT` seconds (default 120) each, with a
  `HOMEFIELD_WATCH_WAKE_BACKOFF` pause (default 30) between them, shared
  by the wake paths (`route-watch wake` per VM, and the demand scaler's
  wake on demand for a dark line) — one slow boot no longer spends the
  whole wake on a single 120 s wait, and the defaults keep a single-VM
  wake well inside the run's 600 s budget. After the per-VM wakes, the
  wake run gives every VM that is up with its runner listed online a
  second restore pass, so entries a wait gave up on are restored in the
  same run when the runner came up later; a pass failure adds to the run's
  exit status and never clears the per-VM failure, and the run record
  stays "failed" even when the pass healed the routing — what says whether
  anything still waits is the pending-restore count, which `status` prints
  for a VM that is up (with the fix: `bin/homefield start --instance
  <name>`; status renders its watcher facts for a Running VM only) and
  `diagnose` raises as a problem — a stopped VM's entries are the
  documented wait for the next start, and diagnose stays quiet about
  them. The count matches the `autoflip` entries by host and
  registration scope only, read-only, no GitHub ask.

- Fixed: six reporting defects `status`, `setup` and `diagnose` carried
  (#333). `status --json` now carries the ephemeral mode's facts the human
  form prints — the saved reset switch, both error records, and whether the
  runner is awaiting its next registration — and `st_collect` resets the
  runner's name, URL and id between VMs, so `fleet status` cannot show one
  VM's runner on the row of a VM that cannot be asked (the workaround
  `fleet status` carried for its own loop is gone with the cause). A child
  that dies before it renders no longer makes a multi-VM `status --json` or
  `diagnose --json` document invalid: the failure is reported as
  `{"instance": ..., "error": ...}`. A transient guest error while reading
  the extra-packages list no longer aborts `diagnose`; the report renders
  with the list unknown. `diagnose` now also reports the instance's
  ephemeral mode and its error records (a problem with re-register as the
  fix), the demand scaler's last tick (a failed tick is a hint, not a
  problem), and the webhook receiver's pieces — agent, config, secret, and
  whether the receiver answers its healthz (a missing secret passes the
  healthz but refuses every delivery, so it is a problem) — each degraded
  piece a problem with its
  fix, in the human and the `--json` form. `setup`'s isolation summary line
  no longer claims a plain pass when the loopback probe was skipped or the
  VM can reach the Mac's loopback: both flag the line. And the
  other-VMs-capacity warning names the resources the VM will actually
  request — the template's `cpus`/`memory` when `--cpus`/`--memory` were
  not given, instead of empty placeholders. Every change is compatible:
  `--json` gains optional keys, and the human forms only say more.

- Fixed: twelve audit bugs (#334), each found by reading the code with the
  tests that pin the fixed behavior added alongside.
  `adopt --jobs` no longer glob-expands a `--jobs` entry against the working
  directory before its validation could refuse one (a `--jobs '*'` listed
  files instead of dying with the usage message), and `adopt`'s routed-guard
  list keeps real newlines — the dedup matched literal `$'\n'` text, so the
  same workflow could be listed twice. `adopt.py cache-keys` skips
  `key:` lines inside a `run: |` script, which are script text, not a
  cache step's option; `mint_jwt` removes the App key file even when the
  write to it failed (the `finally` is now entered after the file exists,
  not only after the `with` closes). `HOMEFIELD_GITHUB_HOST` is validated
  once, before any command runs, and the same rule — starts and ends with
  a letter or digit, no `..` — is what `github_host`, `adopt.py` and
  `report.py` all apply: a leading `-` could reach a command line as an
  option and `..` is not a hostname, and the old per-read checks ran inside
  `$(...)` where bash 3.2 turns `set -e` off, so an unguarded caller could
  carry on with an empty host. The image pre-fetch cleans up its lock and
  the partial download when an interrupt lands during the download (the
  fetch runs in a subshell whose INT/TERM/HUP trap does the cleanup and
  dies with the signal, and the status is taken with `|| rc=$?` because an
  `if ! ( ... )` reads a signal-trap exit as 0 under `set -e`), steals a
  stale lock by atomic rename so two waiters cannot both rm and re-mkdir
  over each other, and names `brew upgrade lima` as the Lima floor's fix
  command. `vm_lookup`'s duplicate definition is gone (the kept copy moved
  its comment), the loopback probe saves the caller's INT/TERM traps and
  `loopback_cleanup` restores them instead of clearing both, and the
  probe's own handler removes the token and error files it would otherwise
  orphan. `provision.sh`'s runner-config `--group` expansion no longer
  fails under `set -u` when no group was given, `job_running` no longer
  matches its own `pgrep` process, and the service-ready wait counts in
  bash arithmetic instead of spawning `seq` — with a counter of its own,
  because `_` is bash's last-argument variable and the loop body's
  commands reset it, so an arithmetic `for ((_; _ < 60; _++))` would
  never end. `version`'s public tag lookup
  and `update`'s gh fallback follow the tag list's pagination (100 tags a
  page), so a repository with more tags than one page can still see its
  newest release. `report`'s worker threads raise one failure instead of
  dying per thread (a thread-local `sys.exit` only kills the thread, and
  one message per failing worker floods stderr while the queued fetches
  still run), the main thread turns the first into the single die message,
  and `cost` renders it in its own voice; `cost`'s usage line names
  `tools/cost.py`, which is how it is run. Every change is compatible.

- Fixed: `diagnose` no longer fails a VM whose automatic fallback is on
  but whose route-watcher agent is missing (#361). The missing agent is a
  capability gap, not a health problem — the fallback still covers stop
  and start, the update did not cause it, and rolling an update back
  cannot fix it — so it is a hint now (`bin/homefield upgrade
  --auto-route` installs it), while the VM's report line and the
  `--json`'s `route_watcher` object still say `not-installed`. Before,
  the missing agent was a problem, so `update --auto` rolled every
  release back forever on a Mac that had opted in and then lost the
  agent — re-downloading and re-upgrading every VM each interval, and
  exiting 1 after the rollback too, for the same reason.

- Hardened: CI's lint no longer skips the two daemon Python scripts —
  `bin/route-watcher.py` and `bin/webhook-receiver.py` are compiled and
  ruff-checked beside `tools/` and `routing-guard/` — and ShellCheck runs at
  the `info` severity the tree is clean at, instead of pinned to `warning`
  above the info-level findings it carried (#335). The tap release
  automation moved from `bin/cmd-tap-release.sh` to `tools/tap-release.sh`:
  it matched `bin/cmd-*.sh`, so every `homefield` invocation sourced it, and
  its git credential helper wrote a persistent `$HOME/.git-cred-helper` that
  nothing removed; the helper now lands in the run's work directory, which
  the caller already clears, and the function declares the variable it was
  missing. The help text is complete — `homefield help` carries the webhook
  subcommand reference and `--help` lists `re-register`, `update` and
  `webhook`. None of it touches the routing guard, its expression or its
  defaults.

- Changed: the host tool's shared primitives live in one place each (#336).
  The scaler's lock and preflight's image-cache lock are `bin/lib/lock.sh`,
  the three LaunchAgents' plists and load/unload are `bin/lib/launchd.sh`,
  and the watcher's and the scaler's wakes share one wait for the runner;
  `cmd-fleet.sh` and `cmd-install.sh` are split (`lib/scaler.sh`,
  `cmd-status.sh`, `cmd-ephemeral.sh`) with no change to any command.
- Fixed, found on the way (#336): `preflight --prefetch` no longer waits
  30 s and skips the download because a killed pre-fetch's pid now belongs to
  an unrelated process; two commands taking over the same dead lock can no
  longer end up both holding it; a live lock owner whose command line cannot
  be read keeps the lock instead of losing it; and a webhook-triggered
  scaler tick follows the `HOMEFIELD_WATCH_WAKE_WAIT`, `_ROUNDS` and
  `_BACKOFF` settings the periodic ticks follow (re-run `webhook setup` to
  pick them up from the route watcher's agent; `upgrade --auto-route` bakes
  what its own shell sets).

## v0.6.1 (2026-12-01)

Bumps the patch from v0.6.0, and it is compatible: every change is a fix,
with no new guard, default or refusal for workflows that pass today.
Consumers keep their `routing-guard@v0.6.0` pin — this release does not
change the guard's expression or rules — and `homefield update` (or a
fresh `install.sh`) moves users to it. The headline fix is the isolation
probe refusing every Rosetta-enabled VM (#348): without it the release
would have refused `install` on a fresh VM and every existing VM's
`upgrade`. Also fixed: `update`'s coordination with the sleep/wake watcher
and demand scaler (#330), `uninstall`/`reset` leaving orphaned
LaunchAgents and stale scaler records (#331), `webhook connect`/`report`/
`cost` ignoring the GitHub host the runner is registered at (#329), and
`re-register --watch` dying on the first VM it cannot probe (#328).

- Fixed: the isolation probe no longer refuses every Rosetta-enabled VM
  (#348). Since #341, `vm/guest/homefield-mount-count` excluded the
  `vz-rosetta on /mnt/lima-rosetta` share only while its `mount` line carried
  the `ro` option — but Lima mounts the share with the `rw` flag (cosmetic: a
  root write into it fails with EPERM, measured 2026-11-26, Lima 2.3.0), so
  every VM built from the shipped `vm/lima.yaml` failed `verify_isolation`,
  and the next release would have refused `install` on a fresh VM and every
  existing VM's `upgrade`. The probe now verifies the promised property
  instead of parsing the line: it attempts a root write into the share
  (directly as root, else through passwordless sudo) and excludes the exact
  line only while the write fails. A share that accepts a write counts as a
  host mount, and so does one the probe cannot run for (no passwordless sudo
  and a non-root shell) — an unprovable share is refused, not trusted. Fresh
  and existing VMs are fixed by the same change; no Lima configuration
  change, because the stored config of an existing VM never gains one.

- Fixed: `homefield update` coordinates with the sleep/wake watcher and the
  demand scaler, never starts Stopped VMs, rolls VM upgrades back completely,
  and no longer defers an auto-update retry by a whole interval (#330).
  Four bugs from a read-only audit of `bin/cmd-update.sh`: (1) `update` never
  acquired `scale.lock`, never checked `route_watcher_is_running`, and never
  reloaded the running `com.homefield.route-watcher` / `com.homefield.webhook`
  LaunchAgents after swapping `$ROOT` — the Python daemons kept executing the
  old tree while spawning newly updated binaries, with a brief `ENOENT` window
  during the two-step `mv`. `update` now stands down while a watcher run is
  live or a tick holds the scale lock (auto: a logged skip; manual: a refusal
  naming the holder), holds the lock for the whole apply and releases it on
  every exit path, and reloads the loaded daemon agents after the swap and
  again after a rollback. The reload restarts the watcher agent, whose
  RunAtLoad start counts as a wake and would run the startup wake — starting
  a stopped VM the update just chose to leave dark, and flipping its routing
  while the upgrade loop is still working (the wake path takes no
  `scale.lock`). The update therefore holds a startup-wake marker for the
  transaction, carrying its pid: the watcher defers the startup wake until
  the marker clears — deferring, not dropping, is what makes it race-free,
  since a watcher still starting when the marker goes (an update with no
  VMs to upgrade finishes in milliseconds, well before python3 and the
  IOKit registration reach the check) would otherwise wake immediately.
  The wait ends on the update's success, failure or die (all remove the
  marker), and a marker left behind by a killed update names a dead pid,
  which the watcher ignores — so it cannot outlive the update that wrote
  it, and one recycled to a process that is not an update does not hold
  the wake. The deferred wake also participates in sleep cancellation:
  the sleep notification cancels it and waits for it to notice before its
  flip (a wake it already started is killed by the sleep side's
  `stop_wake`, the way any wake is), and a flip already running when the
  update's hold clears drops it — either way the reload's wake cannot
  route repositories back to local after the sleep side moved them to
  hosted. Real power-event wakes are not held: a Mac waking during an
  update still gets its VMs back. (2) `update` upgraded Stopped VMs too, waking
  scale-to-zero dark and manually stopped VMs via `ensure_vm` and rolling back
  the entire tool update when one could not be upgraded; Stopped VMs are now
  skipped, never started, with a log line naming each one. (3) When upgrading
  multiple VMs failed partway, the rollback restored `$ROOT` but left the
  earlier VMs on the newer commit; the rollback now re-provisions every VM the
  run already upgraded back to the previous release with the restored tool,
  and reports any VM it could not restore instead of hiding it. (4) `--auto`
  wrote `last_check` before the network and idle checks, so a busy VM deferred
  the next retry by the entire interval, and `StartInterval` jitter (a fire
  seconds early) skipped every other cycle; `last_check` is now written when
  a check cycle completes, a skipped run is retried on the next tick, and the
  gate tolerates a tenth of the interval of jitter.
- Fixed: `uninstall` and `reset` no longer leave orphaned LaunchAgents or
  stale scaler records behind (#331). Three gaps from a read-only audit:
  (1) a VM the demand scaler put dark (scale-to-zero) kept the route watcher
  agent installed forever after its uninstall or reset — `route_watcher_needed`
  counted every `scale-dark` line without honoring the instance exclusion the
  state files get, and nothing pruned the VM's lines from the scaler's
  `scale-dark`, `scale` and `scale-primaries` records. The exclusion now
  covers dark lines too, and both commands prune the removed VM's lines (a
  dark line is a wake request: left behind it has the tick wake a VM that is
  gone); the prune takes the scaler's lock the way the tick does, so it
  cannot write an older snapshot over a line the tick just recorded for
  another VM. (2) `reset --keep-group` kept the state file for the group record it
  carries, and an `auto_route=1` in it held the agent for a VM that was gone;
  the agent removal now excludes the instance whose VM the reset deleted —
  but not one it kept (`--keep-vm`, or a delete that failed), whose state is
  live. (3) `reset --remove-tool` deleted the tool directory under the
  `com.homefield.webhook` (KeepAlive) and `com.homefield.update`
  (StartInterval) LaunchAgents, leaving both crash-looping against the
  deleted paths; the agents are now unloaded and their plists removed before
  the directory goes, and only when the agent's own program path is inside
  the tool dir being removed — the full baked path, not a directory
  substring, so an installation whose directory merely begins with this
  one's name keeps its agents, the way the wrapper removal only takes
  commands that run this install.
- Fixed: `webhook connect`, `report` and `cost` now reach the GitHub host the
  runner is registered at (#329). Their `gh api` calls took no `--hostname`
  and ignored `HOMEFIELD_GITHUB_HOST`, so on a GitHub Enterprise Server or
  GHE.com host the connect subscribed the webhook on github.com and the
  reports read github.com's runs (gh's ambient `GH_HOST` deciding where they
  landed). They follow the same rule every other gh call takes: the host
  from `HOMEFIELD_GITHUB_HOST` (github.com by default), passed explicitly.
  The connect's hooks list is also captured and checked instead of piped
  into `head -1`, which under `set -o pipefail` aborted `webhook connect`
  and `webhook setup` (the tunnel list) with exit 1 and no output — gh's
  error silenced by `2>/dev/null`, the abort silent with it. The connect
  now refuses naming the repo, with gh's own error still on stderr, and
  setup names the tunnel list to run to see why. `report`/`cost` refuse a
  `HOMEFIELD_GITHUB_HOST` that is not a hostname, as `adopt` does.
- Fixed: `re-register --watch` no longer dies on the first VM that cannot be
  probed (#328). A Stopped (or suspended) VM was asked whether a job was
  running, the probe died on a VM that cannot be asked, and `die` exits — so
  one VM a hand had stopped, or one that was momentarily unreachable, ended
  the watch for every ephemeral runner on the Mac. A VM that is not Running
  is now waited on until it runs, a VM that cannot be asked is a warning and
  a retry on the next cycle, and a re-register attempt that fails inside a
  cycle — including one that dies midway, such as on a failed token fetch —
  is a warning too: the loop moves on to the next VM and the next cycle
  instead of ending.
- Fixed: the re-register's recovery clone stops a base VM a hand started
  before cloning from it (#328). `limactl clone` refuses a running source,
  so a VM that was gone with its base running could never be recovered — the
  clone failed every cycle. The reset cycle already stopped a running base;
  the recovery path does now too, and a base that cannot be stopped is
  recorded in `ephemeral_error` for `status` and retried on the next cycle.
  The recovery path also no longer queries the base when the reset is off
  (it died there with a confusing message about a VM it had no business
  asking about, and a stale base name from another VM in a multi-VM watch
  could be the one queried).
- Fixed: `upgrade` on a `--reset-vm` runner upgrades the base VM with the
  working VM (#328, deciding what #297 left open). Every re-register with the
  reset on clones a fresh VM from the base, so a base left on the old
  packages meant the next reset wiped the upgrade — new packages, preset
  hooks and the runner version included. The base is started, provisioned
  prepare-only (the mode that built it, with the same packages, hooks and
  job-cleanup switch the working VM got), and stopped again for the next
  clone. A missing or foreign base makes `upgrade` refuse instead of leaving
  the reset silently broken: rebuild the base, or pass `--no-reset-vm` to
  drop the reset.
- Fixed: a re-register no longer drops the provision run's own EXIT cleanup
  or leaks its `.env` temp files (#328). The re-register replaced the run's
  EXIT trap with its own restore, so the run's temp files and any
  `on_failure` an earlier step armed were lost on the way out; the trap now
  chains both (the run's `on_exit` first, so its `$?` is still the script's
  exit status, then the restore). The three `.env` hook-line edits shared one
  helper whose temp file is removed on the failure way out too — a failed
  `install` used to exit between the `mktemp` and the `rm` and leave the file
  behind in the guest.
- Fixed: provisioning (`install`, `upgrade`, `re-register`) and the preset
  hook copy no longer use a `RETURN` trap to remove their guest staging
  directory (#327). A failed copy or provision step returned without
  disarming the trap, which stayed armed in the calling function and fired
  again when that function returned, with the original stage variable gone.
  Under `set -u` this crashed the caller with `stage: unbound variable`; in a
  caller with its own `stage` variable it removed that directory in the guest
  instead. Every bash, not only macOS's 3.2, behaves this way. A failure in
  the preset hook copy dies, and an exit fires no `RETURN` trap, so it left a
  `/tmp/homefield-stage-*` directory in the guest; every failure path now
  removes it (a run killed mid-copy can still leave one, which is private to
  the login user and harmless). The hook copy also stops clearing a caller's `set -f`.
- Fixed: the sleep/wake watcher's wake side started every VM whose automatic
  fallback was on, whether or not it was running when the Mac slept — every
  Mac wake, login, reboot, or LaunchAgent restart booted the scale-to-zero
  fleet the demand scaler had put dark (defeating `HOMEFIELD_SCALE_ZERO=1`)
  and every VM a hand `stop` had put down, burning full idle cooldowns with
  zero demand (#326). The sleep side now records the VMs that were running
  (a `sleep-running` line per VM, in the watcher's state directory), and the
  wake side starts only those: a VM that was not running at sleep stays down
  — a stop's own paths bring it back, the operator's `start` or the tick's
  wake on demand for a dark line — and a stop of any kind (plain,
  `--route-hosted`, `fleet stop`, the scaler's zero-stop) cancels the VM's
  wake eligibility by dropping its line — a stop of an already-stopped VM
  (a wake start that failed leaves the VM Stopped with its line still in
  the record) drops it too. The record is rewritten whole by
  every sleep run, with the previous record's still-pending lines carried
  over: a VM still Stopped with a valid line is a recovery that has not
  finished (a wake whose start failed, or one the Mac slept again before it
  reached), and only a VM gone from Lima's list, or an explicit stop,
  removes its line — the next wake retries the start. Otherwise a line goes
  when its VM is up again, so a wake that
  runs without an intervening sleep (a LaunchAgent restart) does not start a
  VM that has since been stopped by hand. The record's writers (the sleep
  pre-pass's store, the explicit-instance sleep's add, the stop and wake
  sides' drop) hold a lock while they rewrite it: atomic rename alone does
  not stop two overlapping writers from reading the same record before
  either replaces it, and the last rename would resurrect a line the other
  removed. A lock left behind by a killed writer is stolen once its owner
  is gone — including a lock whose writer died before it could write its
  owner, which is stolen once it has stayed undescribed through the wait —
  and a live owner is never stolen, however long it holds the lock. The
  reclamation is fenced: it only removes a lock whose owner is still the
  dead pid the writer saw, and it removes the directory by a rename that
  only one contender can win, so two reclaimers cannot take each other's
  replacement lock — and a transaction whose lock was taken over mid-flight
  gives up and retries rather than writing under another writer's lock.
  Instead a writer waits a live holder out (half a minute by default, which covers a
  sleep-side store: the sleep budget kills a sleep run before it could
  hold the lock longer), and a writer that still cannot get the lock
  leaves the record as it is, loudly on the stop side (the stop says the
  wake eligibility is uncertain and to run it again). The
  store also re-proves each recorded VM under the lock: a stop that
  completed between the pre-pass's status read and the store must not be
  undone by the stale snapshot putting the stopped VM's line back, while a
  Lima that cannot be asked at the re-prove keeps the line (the phase-1
  proof stands; only a confirmed Stopped loses it). A sleep run whose pre-pass cannot
  read a Running VM's runner identity still stores the record (the flip
  fails safe, but the VMs' Running statuses were proven); the record is
  stored after the statuses and before any guest identity is read, so a
  guest that hangs in its read — the sleep budget killing the whole run —
  cannot erase it either. Only a pre-pass that cannot prove the statuses at
  all leaves the previous record.

- Fixed: three races in the route-watcher agent itself (#326). The agent
  handled no SIGTERM, so unloading the LaunchAgent (or shutting the Mac
  down) left its detached wake recovery and scaler tick running for their
  whole budgets — minutes to half an hour of flipping repositories with no
  agent behind it; the agent now kills both on SIGTERM and SIGINT, and its
  run loop runs in bounded slices so the handler (a Python-level one, which
  only runs at a bytecode checkpoint of the main thread) gets a checkpoint
  while the Mac is quiet — an unbounded `CFRunLoopRun` would have kept the
  handler unreachable until the next power event. The scaler's loop is now
  parked across the sleep-side flip (a WillSleep kills the running tick but
  the loop's next interval could spawn a fresh one mid-flip, routing
  repositories while the flip was routing them the other way); the wake
  sets the gate again, and a cancelled sleep (WillNotSleep) does too. And
  the tick threads cleared the shared process handles without an identity
  check, so an older run's exit could clear a newer run's handle and leave
  it unknowable to a later kill; `kill_tree` signalled the process group of
  a run that had already exited, whose group id could belong to someone
  else by now.

- Fixed: four bugs in the route command and the automatic fallback's host
  and validation handling (#325). `route_stop_fallback` compared every
  routing record's host against a hardcoded `github.com` while the stop
  itself accepted a GHE.com host, so stopping a `*.ghe.com` VM skipped that
  host's own records — the repositories it was taking down — and could flip
  a same-scope `github.com` record instead, sending a github.com
  repository's jobs to hosted while its own runner was still up; the stop
  now flips only its own host's records, the same rule the start-side
  restore already applied. The still-served check's group lookup matched a
  repository name as a regex and case-sensitively (`grep -qx`), so a dot in
  a record's repository name (`acme/ap.`) matched a different listed
  repository (`acme/api`) and a casing difference hid a match; it is a
  literal, case-insensitive whole-line match (`grep -Fixq`), as GitHub
  treats names. `route --events` persisted an empty or comma-only list
  (`--events ,,,`), which the demand side's jq filter then turned into a
  `select(())` syntax error and a failed tick, and the canonicalizing split
  expanded globs (`--events '*'` read the working directory's file names as
  events); an empty list, an empty item inside one, and a glob are refused
  now, and the split is glob-free. And the fallback's and the seeding's
  group-admission check called `runner_serves_repo` bare and read `$?`
  afterwards, so under `set -e` — the way `bin/homefield` runs — a group's
  normal "does not admit this repository" answer (status 1) aborted the
  whole stop-side flip or seed mid-loop; the status is captured
  set-e-safely now.

- Hardened: the webhook receiver and its CLI (#324). The receiver rejects a
  malformed delivery (a payload that is not a JSON object, a truncated body)
  with a generic 400 instead of dropping the connection or crashing on it;
  a response sent before the body is read (404, 411, 413) closes the
  connection, so an unread body can no longer be parsed as the next
  keep-alive request; `HOMEFIELD_WEBHOOK_MAX_CONNECTIONS` below 1 falls
  back to the default instead of crashing the agent at startup, and a
  failed thread start no longer leaks a connection-cap permit; the tick
  bookkeeping takes the spawn lock, the reaped-pid record is bounded, and
  SIGTERM can no longer wake the tunnel supervisor into an orphaned
  `cloudflared` child. `webhook connect` writes its request body to a
  0600 `mktemp` removed by an EXIT/INT/TERM trap instead of a fixed path
  in the state dir (an interrupt during the `gh api` call can no longer
  leave the secret on disk, and concurrent connects cannot clobber each
  other); `webhook setup` refuses a `--port` outside 1–65535; `webhook
  status` no longer reports an unrelated process listening on the port as
  the receiver, and refuses unknown arguments; the LaunchAgents re-resolve
  `python3` from their baked PATH at every start, so a brew upgrade that
  moves it no longer breaks them; and `upgrade --auto-route` now refreshes
  the installed webhook agent's plist along with the route watcher's, so
  its baked `HOMEFIELD_SCALE_*` policy cannot go stale; the refresh
  preserves the settings the setup baked (tunnel name, state dir,
  receiver tuning) for anything the upgrading shell does not carry, so a
  receiver installed with a `HOMEFIELD_WEBHOOK_TUNNEL` override does not
  silently switch to the default tunnel.

- Fixed: the per-job cleanup hook no longer wipes `/tmp` entries the guest
  keeps across jobs — the `systemd-private-*` directories of PrivateTmp
  services (`systemd-resolved`, `systemd-timesyncd`, ...) and a provision
  run's `homefield-stage-*` staging directory. Everything else a job left is
  still removed. `homefield-maintenance` no longer crashes when the runner's
  `.service` file is missing (the upgrade runs with nothing to stop, the way
  the host-side `stop_runner` reads that state), and it restarts only a
  runner it stopped itself: a service that was already stopped when
  maintenance ran — a provision run mid-re-register, a cut-off
  deregistration — stays stopped, and a required reboot is left to whatever
  stopped it; a restart that fails after the upgrade fails the run instead
  of reading as success. The isolation probe now verifies the read-only
  promise of the Rosetta share by attempting a root write into it:
  `vz-rosetta on /mnt/lima-rosetta` is excluded only while the write fails
  (Lima's mount line says rw, but the flag is cosmetic — #348); a share that
  accepts a write counts as a host mount and refuses the VM (#323).

## v0.6.0 (2026-11-24)

Bumps the minor from v0.5.10, and it is breaking — for consumers of the
routing guard and for `homefield` users alike. A workflow that passed
`routing-guard@v0.5.10` may fail `@v0.6.0`: the guard now refuses shapes it
cannot attribute to a job (the failure messages say how to write the plain
form). A `homefield` install that passed an earlier release's token guard
may refuse to install or re-register: a registration or removal token now
never enters a VM that has run jobs, and the moves that would put one there
are refused with the command to run instead. Four security
advisories are fixed; see [docs/security.md](docs/security.md).

- **Breaking for consumers of the routing guard**: the guard now refuses workflow shapes it cannot attribute to a
  job, and fails any job it read no routing for. Inside `jobs:` a line that
  opens a flow mapping or sequence, or starts an alias, an anchor or a tag,
  fails — a job written as a multi-line `{...}` mapping, or an alias as a
  job body or as a mapping key, puts the job's real keys where the body
  scan sees data — and a quoted scalar left open at the end of a line
  fails, because a continuation line may sit at any indentation, where it
  reads as a key. A job for which the scan read neither a job-level
  `runs-on` nor a local `uses:` fails too, even though GitHub would run it
  hosted: a job the check cannot vouch for is the shape a bypass hides in.
  Write multi-line text as a block scalar (`name: >-`) and give every job
  an explicit `runs-on`. A workflow that passed an earlier release may fail
  this one; the failure messages say how to write the plain form.
  `homefield adopt` reads a quoted top-level `"jobs":` / `'jobs':` key the
  way the guard does, and fails closed when the guard step's job cannot be
  read, so a guard disabled at the job level under a quoted key is no
  longer accepted.
- **Breaking for `homefield` users**: a
  registration or removal token must never enter a VM that has run jobs.
  Jobs run root-equivalent inside the guest, so a root process a job left
  behind could read the token from the provisioning process's environment.
  `provision.sh` refuses a token when the VM's `_work` exists, and
  `uninstall` and `reset` delete the registration through the GitHub API
  from the Mac, so no removal token enters the guest at all. The
  registration boundary itself is host-side: the state file records whether
  a runner has ever been registered on this VM, and `install` refuses a
  registered VM even when its `_work` is absent — the directory is the
  job's root's to delete, so the guest's answer is not the boundary
  (`upgrade` records the same, so state files predating the record are
  covered too). The record is written before the token enters the guest,
  not after provisioning returns: provisioning starts the runner before
  its later steps finish, and a failure past that point must not leave a
  VM running jobs without the record (a failed install then needs `reset`
  + `install`, which the refusal message says). Deregistration writes the
  record too, so a VM installed before the record existed (never
  upgraded) cannot become token-eligible after a deregistration that
  keeps the VM. A `reset` that keeps the
  VM (`--keep-vm`, or a delete that failed) keeps the record too, so a
  retained VM cannot be re-registered into; `reset` that deletes the VM
  drops the record with the state file. `re-register` re-registers only a
  VM it has just cloned
  fresh from the base: a reset that was skipped leaves the old VM, and
  re-registering it in place is refused even when `_work` is absent.
  Deregistration order changed: the VM's local cleanup runs first, while
  the registration still exists on GitHub, with the registration files
  backed up before anything is removed (one failed copy aborts the cleanup
  with nothing removed) — a failure there restores the
  files and the service, and the runner keeps taking jobs; the
  irreversible API deletion goes last, and a failed one restores the same
  backup and says to fix the cause and re-run; a restore that itself fails
  partway keeps the backup in the VM and says the runner is registered but
  offline, with the backup's path for a hand recovery. A move is now a fresh
  registration — `bin/homefield reset --instance <name>`, then `install` at
  the new scope; the in-place `RUNNER_REREGISTER=1` move remains only for a
  VM that has never run a job (the operator asserts it; the script's
  `_work` check is a safety net, not a boundary). An ephemeral re-register
  with the VM reset off is refused: re-register with the reset on
  (`install --ephemeral --reset-vm`) so every cycle starts from a fresh
  clone. Runbook: the trust boundary, moving a registration, and the
  removal failure paths.
- Documented: the `webhook setup` hostname must be a first-level subdomain
  of the Cloudflare zone's domain (`webhook.example.com`, not
  `webhook.ci.example.com`). The zone's free Universal SSL certificate
  covers only the apex and `*.<domain>`, so a deeper name gets a TLS alert
  40 at the edge and no delivery reaches the tunnel — found live setting
  the production receiver up. Runbook and `docs/cli.md`.

## v0.5.10 (2026-11-24)

Bumps the patch from v0.5.9, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.9` pass `@v0.5.10` as well. The changes are two webhook
receiver fixes found on the live receiver the day v0.5.9 shipped; nothing a
consumer's workflow does changes.

- Fixed: `webhook status` reported "installed but not loaded" for a loaded
  receiver. The check ran `launchctl list | grep -q`, and `grep -q`'s early
  exit SIGPIPEs the producer of the ~18 KB agent list — which
  `set -o pipefail` turns into a failed pipeline and a false negative
  (found on the live receiver the day v0.5.9 shipped; the LaunchAgent was
  running the whole time). The status now captures the list and matches it
  in bash, with no pipe to signal; the suite's launchctl stub pads its list
  past the match so the old pattern fails and the fix is pinned.
- Fixed: `webhook connect` could not create the hook at all. The create
  payload named the hook `"webhook"`; GitHub's create-repository-webhook
  API requires `"web"` and answered 422 (Hook.name invalid) — found on the
  first live connect, which the stubbed suite never validated. The suite's
  gh stub now rejects any payload whose name is not `web`.

## v0.5.9 (2026-11-24)

Bumps the patch from v0.5.8, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.8` pass `@v0.5.9` as well. The change is in the local
tool's opt-in webhook receiver; nothing a consumer's workflow does changes.

- Added: the opt-in webhook receiver ([#309](https://github.com/i2Dev-com/homefield/issues/309)).
  `homefield webhook setup --hostname <fqdn>` wires a cloudflared named
  tunnel to a loopback receiver (the `com.homefield.webhook` LaunchAgent;
  the one-time `cloudflared tunnel login` is a browser flow, and the
  hostname needs a domain on the Cloudflare account), and `homefield
  webhook connect <owner/repo>` subscribes a repository's `workflow_job`
  webhook (repo admin, through gh; safe to re-run). Every delivery is
  authenticated with GitHub's `X-Hub-Signature-256` HMAC over the raw
  body against the 0600 secret before anything else happens, and a
  verified delivery spawns one `fleet watch --max-ticks 1` tick — so a
  dark VM's wake (and the idle side's stop) no longer waits up to the
  route-watcher's 60-second tick interval. The receiver is a doorbell,
  not a brain: the payload decides nothing, the tick's demand filter
  stays the only decision point (a delivery for a job the routing would
  never send here costs one harmless evaluation), and the tick lock
  serializes a webhook tick with the route watcher's own. A
  webhook-spawned tick runs under the same `HOMEFIELD_SCALE_TICK_BUDGET`
  the route watcher gives its ticks (a hung tick is killed with its
  process tree, on the budget and at receiver shutdown), the route
  watcher's sleep side kills a running webhook tick before the
  sleep-side routing flip, and the endpoint is bounded against peers
  that never speak (a read deadline and a connection cap, both
  env-tunable). `webhook status` reports the pieces; `webhook remove
  [--purge]` takes them down, and `webhook connect` refreshes an
  existing hook with the current secret, so a remove + re-setup secret
  rotation cannot leave GitHub signing with the old one. `webhook setup`
  refuses a hostname that already has a DNS record unless
  `--overwrite-dns`: the route error does not say what the existing
  record points at, and a record aimed at another tunnel or service
  would silently swallow every delivery. Without the setup, the tick
  design is unchanged. `webhook status` and the runbook's receiver
  section document the trade: one more always-on agent, and a public URL
  that accepts GitHub's authenticated deliveries (anything else gets a
  generic 403 before the body is parsed).

## v0.5.8 (2026-11-23)

Bumps the patch from v0.5.7, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.7` pass `@v0.5.8` as well. The change is in the local
tool's demand scaler (scale-to-zero's wake side) and in the records `route
local` writes; nothing a consumer's workflow does changes.

- Fixed: the demand scaler's hosted-activity demand (`hosted_activity_since`) counted a workflow run in `queued` or `in_progress` status even when the consumer's routing expression would have kept it hosted — a scheduled workflow (the guard's `events` defaults to `pull_request`), a Dependabot PR (`dependabot` defaults to `hosted`), a fork pull request in `guards` mode. Such a run can never take the local runner, so with scale-to-zero on it read as urgent hosted activity and woke the dark VM every tick after a stop — a wake/stop cycle on a schedule instead of on work that kept the VM up most of the night (measured on this Mac: seven wake/stop cycles between 00:51 and 12:01, each keeping the VM up the full ~17-minute idle cooldown — about two hours of uptime in eleven, ~18% duty cycle, from scheduled workflows and Dependabot PR runs that would never have used the machine). The routing and autoflip records now carry the consumer's guard options after the host (`route local --events push,schedule --dependabot local --mode simple`; the defaults are the guard's defaults), and a run counts as demand only when the record's profile would route it — the same standard the queued-demand lookup already applies. A record without the option fields (one written before #315) carries no profile: the stop/start cycle preserves that shape, and the demand side stays permissive — every active run counts, the model the scaler had before #315 — until `route local` or `adopt` records the profile, because guessing the guard's defaults would silence a simple-mode repository's push and schedule demand for good. An unreadable runs or jobs list still fails safe (#315).

## v0.5.7 (2026-11-23)

Bumps the patch from v0.5.6, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.6` pass `@v0.5.7` as well.

### Fixed

- The demand scaler's hosted-activity demand ([#313](https://github.com/i2Dev-com/homefield/issues/313)): `hosted_activity_since` counted a workflow run in `queued` or `in_progress` status even when the run has no jobs behind it. GitHub keeps a run whose head branch is gone listed as queued forever, so with scale-to-zero on, such a row read as urgent hosted activity and woke the dark VM every tick after a stop — a wake/stop cycle on a schedule instead of on work, which kept the VM up most of the time and flapped the flipped repositories' routing every cycle. A run now counts only while it still has a queued or in_progress job behind it, the same standard `queued_wait_since` applies; an unreadable jobs list fails safe.

## v0.5.6 (2026-11-22)

Bumps the patch from v0.5.5, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.5` pass `@v0.5.6` as well. Highlights include scale-to-zero
and wake-on-demand for the fleet demand scaler (`HOMEFIELD_SCALE_ZERO`, #305 —
the `0 → N` column the Alternatives matrix answered ⚠️ before), the Homebrew
install command fix, and idempotent tap release automation.

### Added

- Scale-to-zero and wake-on-demand for the fleet demand scaler ([#305](https://github.com/i2Dev-com/homefield/issues/305)): `fleet watch` now covers the whole `0 → N` column, not just the N side. **Scale to zero** is opt-in (`HOMEFIELD_SCALE_ZERO=1`, baked into the route-watcher agent's plist like the other `HOMEFIELD_SCALE_*` tuning): after the same idle cooldown the secondaries use, the tick stops the fleet's own VMs through the real `stop` — which flips an automatic-fallback VM's routed repositories to hosted first, so the dark Mac's jobs still run — and every VM its stops put down gets a line in a `scale-dark` record,
written before the stop (the record is the only proof of
scaler-owned shutdown, so a write that fails defers the stop — a VM
stopped without its line would be treated as hand-stopped by the next
tick), provided the tick could capture the wake identity the record
matches against while the VM still runs (a stop without it is deferred
— a stopped guest cannot be asked, and a line that cannot be matched
is a stranded VM): that VM is dark by the scaler's hand, and the
record keeps the agent installed (its ticks are what can wake the
fleet). **Wake on demand** fires only for a VM with a dark line (a VM the user stopped by hand stays down): queued jobs waiting for a routing label wake it after the usual `HOMEFIELD_SCALE_WAIT` proof, and runs an automatic flip moved to hosted wake it at once, since those are hosted minutes being spent. The wake starts the dark VM whose recorded label, host and registration scope match the demand — an organization runner's group must admit the repository too, the same check the up-scale side makes — and never an unrelated one: a start that could not serve the demand would drop its dark line and strand the jobs anyway. The record is per VM, so one scope's wake does not strand another's: the second dark VM stays wake-eligible on a later tick even while the first runs. The started VM's flipped repositories come back the watcher's wake way (a bounded online wait, then the restore) — and a start that lands but does not prove out still ends the pass, one VM per tick, with the failure surfaced: the VM is up and eligible all the same, and a second start could not serve the next demand any better than the runner already online — a queued demand an idle running runner on this Mac already serves wakes no dark VM for the same scope (the run is dependency-bound, and a started VM would idle out behind the same wait), while unrelated scopes still wake and the hosted source keeps waking — and a VM whose Lima status could not be read blocks the wake for a partly-running fleet the same way it does for a dark one; a woken secondary gets a fresh idle clock — the same reset the up-scale side's secondary start does, so the next tick gives it the cooldown to pick up a job instead of stopping it on sight — and a restore that did not land is retried on later ticks while the VM runs online. The webhook receiver a cloud autoscaler would use stays out on purpose — the Mac sits behind NAT and the tick needs no inbound configuration — and remains tracked in [#309](https://github.com/i2Dev-com/homefield/issues/309). ([`bin/cmd-fleet.sh`](bin/cmd-fleet.sh), [`bin/cmd-routewatch.sh`](bin/cmd-routewatch.sh), [`tests/fleet.sh`](tests/fleet.sh), [`docs/runbook.md`](docs/runbook.md), [`docs/cli.md`](docs/cli.md))

### Fixed

- The documented Homebrew install command works on current Homebrew ([`README.md`](README.md), [`docs/tap.md`](docs/tap.md), [`formula/homefield.rb`](formula/homefield.rb)): Homebrew's tap trust refuses the short `brew install homefield` from a tap the machine has not trusted yet, so the docs now use the fully qualified `brew install i2Dev-com/homefield/homefield` — Homebrew's per-item trust, which trusts exactly this formula and needs no extra step — and note that the short form works once the formula is trusted. Verified end to end on a machine with the install.sh-managed tool already on `PATH`: tap, install, link, `homefield version` and the formula's own `brew test` all pass, and the existing install.sh launcher is left in place.

- The tap release automation is idempotent on a re-run ([`bin/cmd-tap-release.sh`](bin/cmd-tap-release.sh), [`tests/formula.sh`](tests/formula.sh), [`docs/tap.md`](docs/tap.md)): re-running the release for a tag whose formula the tap already carries — a retry after a failed run, or a manual run — used to fail on an empty `git commit`. The run now recognizes the up-to-date formula, reports it, and exits 0. The workflow can also be run by hand (`workflow_dispatch`, with the release tag as the `tag` input) for a backfill when the tap repository was created after a release, or a retry, without cutting a new release.

## v0.5.5 (2026-11-21)

Bumps the patch from v0.5.4, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.4` pass `@v0.5.5` as well. Highlights include GitHub
Enterprise Server and custom GitHub hostname support, the automatic hosted
fallback around VM stop/start and Mac sleep/wake (the `route-watcher`
LaunchAgent), the fleet demand scaler (`homefield fleet watch`), the per-job
cleanup hook (`--job-cleanup`), opt-in ephemeral runner VM resets
(`--reset-vm`), removal of the reset base VM with `uninstall`/`reset`, a
self-hosted runner comparison matrix in the README, a docs-only CI fast path,
a bounded test-suite worker pool, and a no-retest gate for already-tested
squash merges on `main`. To upgrade, run `homefield update` (for `install.sh`
installs) or re-run the README one-liner to update the host tool, and run
`homefield upgrade` on existing VMs to pick up the updated guest
provisioning. Consumers of the routing guard can bump `routing-guard@v0.5.4`
pins to `@v0.5.5` at their leisure.

### Added

- GitHub Enterprise Server and custom GitHub hostname support ([#287](https://github.com/i2Dev-com/homefield/issues/287)): the GitHub host a command works on comes from `--url https://<host>/<owner>[/<repo>]` when it names one, else `HOMEFIELD_GITHUB_HOST`, else `github.com`, and every gh call takes it explicitly (`--hostname`, or gh's `[HOST/]OWNER/REPO` form for `--repo`), so it follows the registration instead of gh's ambient `GH_HOST`. The runner URL validation (`vm/provision.sh`) accepts any GitHub host, the owner lookup maps the host to its API the way gh does (`api.github.com`, `api.<host>` for a `*.ghe.com` subdomain, `<host>/api/v3` for GHES), and `adopt`'s GitHub App token flow follows `HOMEFIELD_GITHUB_HOST` too (`GITHUB_API_URL` still overrides; the minted token is exported as both `GH_TOKEN` and `GH_ENTERPRISE_TOKEN`, since gh serves a GHES host from the latter). `setup`'s preflight gh check and login offer ask the registration host's login, its routing offer delegates to `adopt` in the registration host's environment, and the hand-run hints carry `HOMEFIELD_GITHUB_HOST` when the host is not github.com. The routing and `autoflip` records carry the host as a third field (a line without one, written before this change, reads as github.com), so runners for the same owner/repo on github.com and a GHES host do not consume each other's pending restores, the `group_created` record carries the host too (so `reset` finds the group on the server install created it on, even when the registration never happened and the VM is gone), and `adopt --setup`'s continuation command carries `HOMEFIELD_GITHUB_HOST=<host>` for the same reason. Two github.com-only behaviors are guarded: `route hosted` refuses and the stop-side hosted fallback skips on a host without GitHub's hosted runners — a GHES host, which has none (a GHE.com data-residency host has hosted Linux and Windows runners, and the fallback's labels are Linux ones, so both work there). What is not included: `adopt`'s generated routing guard keeps its hosted fallback (`ubuntu-latest` by default), which only exists on github.com — on a GHES host the local routing guard works but the hosted fallback label matches nothing.
- Automatic hosted fallback around VM stop/start ([#286](https://github.com/i2Dev-com/homefield/issues/286), part 1): `stop --route-hosted` flips every repository routed to this runner (`route local`) to hosted before the VM stops, but only when no *other* online runner in the scope serves the routing label, so a single-runner Mac hands its queued jobs to GitHub's runners instead of leaving them queued behind a VM that is down, and a multi-runner fleet keeps routing locally while one VM stops. The flipped repositories wait in a host-side `autoflip` record and `start --route-local` routes them back once the runner is taking jobs again; a manual `route local` for a flipped repository clears its pending restore, so the operator's routing label wins over the stop's. `install --auto-route` (or `upgrade --auto-route` on an existing VM; `--no-auto-route` turns it off) makes plain `stop` and plain `start` do both, every time. `fleet start`/`fleet stop` pass the flags through to every VM. A fallback that cannot be proven (GitHub unreachable, the runner missing from its list, a flip that fails) flips nothing, still stops or starts the VM, and exits 1: fail-safe keeps jobs routing locally. Switching the fallback on seeds the routing records from the registration's own repositories, so installs that adopted before it existed are covered from the first stop: recorded repositories keep their own label, and unrecorded ones are taken under this runner's label only when no other runner in the scope with a different label can also serve them (an ambiguous repository is left unrecorded with the by-hand command, like every other seeding failure). The still-served check asks the other runners' groups whether they admit the repository, since runners in different groups can share a label. On a GitHub host other than github.com the stop-side fallback skips with a warning, because a GHES host has no hosted runners to fall back to (a GHE.com data-residency host has hosted Linux and Windows runners, and the fallback works there; [#287](https://github.com/i2Dev-com/homefield/issues/287) added the host support); autostart at login boots the VMs but does not run `homefield start`, so restore needs the sleep/wake watcher (part 2, to be filed).
- Sleep/wake watcher: run the automatic hosted fallback when the Mac sleeps and when it wakes up or logs in ([#290](https://github.com/i2Dev-com/homefield/issues/290), part 2 of the #286 fallback): `install --auto-route` and `upgrade --auto-route` also install a LaunchAgent (`com.homefield.route-watcher`) whose helper (a small Python program in the installed tree, since python3 is already a prerequisite) receives macOS's power events and runs the new `homefield route-watch` command's two modes. `route-watch sleep` runs the part 1 flip without stopping the VMs: every Running VM whose own `auto_route` is on has its routed repositories flipped to hosted, so jobs queued while the Mac is away run on GitHub's runners, and the flipped repositories wait in `autoflip` for the wake side. A VM with a job running is skipped (the same rule `stop` applies), and so is a VM that cannot be asked whether one is: neither is flipped and neither's records are touched. Because every runner on the Mac goes away together at sleep, the flip's still-served check excludes every HomeField runner on this Mac (`route_stop_fallback` takes an optional list of runner names to treat as gone, scoped to each runner's registration url so one org's local runner cannot exclude a same-named remote runner of another org), so two VMs sharing a label do not leave each other's repositories served. `route-watch wake` starts every VM whose `auto_route` is on if it is not running, waits for each runner to be listed online (up to `HOMEFIELD_WATCH_WAKE_WAIT` seconds per VM, default 120), and runs the start-side restore; a VM that does not come back, and a GitHub that cannot be asked, keep their pending entries for the next `start` or the next wake, and the run says so. The wake side runs in a thread of its own, and a sleep notification kills a still-running wake recovery before the sleep-side flip, so the repositories are never left routed to a runner that is about to disappear with the Mac. A VM with `auto_route` off is never touched by the watcher on either side. The watcher is fail-safe like the rest of the fallback: a flip that cannot be proven, a VM that cannot be asked or started, or a restore that cannot run leaves the records as they are and the run is recorded as failed. Each run is recorded in the watcher's own state file, in a `route-watcher` subdirectory of the state directory (a subdirectory, so a VM named `route-watcher` cannot share its state file with the watcher's record); `status` shows the last run for every VM with the fallback on, and `diagnose` reports a missing agent as a problem with the fixing command and a failed run as a hint naming the log (the `log` file in the same subdirectory, where the agent's stdout and stderr land). macOS grants about 30 seconds before it forces a sleep, so the sleep side is bounded by `HOMEFIELD_WATCH_SLEEP_BUDGET` (default 20 s): a flip that overruns is killed and logged loudly — the whole run's process group, so a multi-VM run's per-VM children cannot outlive the budget — and the kill cannot lose the restore intent, because the pending `autoflip` entry is written before the flip's stuck-job recovery (its slowest part); the repositories the flip did not reach keep their routing until the next wake or start. The `HOMEFIELD_WATCH_*` variables an operator sets when installing are baked into the agent's plist environment, so the agent runs with the tuning the installer chose, not the defaults. `--no-auto-route`, `uninstall` and `reset` remove the agent when no remaining VM on this Mac has the fallback on (the agent is per-Mac, the switch is per-VM), and `install`/`upgrade --auto-route` without python3 die early with the fix, before anything is created.
- Opt-in per-job cleanup hook (`bin/homefield install --job-cleanup`, or `upgrade --job-cleanup` on an existing VM; `--no-job-cleanup` turns it back off): adds the runner's `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` hook, which after every job removes stopped containers and unused custom Docker networks, the job's build state under `_work` (runner-owned `_` entries kept) and everything in `/tmp`, while tagged images, BuildKit layers and apt/preset packages stay warm. The switch is saved in the guest and in the instance state, so later runs, upgrades and ephemeral re-registers keep it. The hook runs before the job's result is finalized, so it warns and moves on instead of failing the job; the daily `homefield-cleanup` timer stays as the backstop either way ([#285](https://github.com/i2Dev-com/homefield/issues/285)).
- Opt-in VM reset for ephemeral runners (`bin/homefield install --ephemeral --reset-vm`; `upgrade --reset-vm`/`--no-reset-vm` and `re-register --reset-vm`/`--no-reset-vm` on an existing VM): install provisions the VM unregistered (a prepare-only provision run), clones it while stopped to a base VM `<instance>-base` (an instant APFS copy-on-write clone via `limactl clone`), and only then registers the working VM, so the base stays behind as the stopped, unregistered source every later reset clones from. Each `re-register` with the reset on — one-shot or `--watch` after every job — stops the VM, deletes it, clones a fresh one from the base and registers that instead, so every job starts from a clean root disk (packages/hooks/timers survive, since they live in the base's disk image; Docker images and caches do not). The switch is saved in the instance state (`reset_vm=`); a reset that cannot run (no base, or a stop/delete that failed) is skipped with a `reset_error` `homefield status` reports, and the old VM is re-registered as it is; a clone that fails after the delete records `ephemeral_error` and the next watch cycle (or a manual re-register) clones the VM back from the base. `vm_instances` skips `<instance>-base`, so `start`/`stop`/`status`/`fleet`/`--watch` never touch the base (name it with `--instance` to act on it). The base is marked as a reset base in its stored Lima config when install clones it, and only a marked base is ever replaced: an ordinary runner that happens to be named `<instance>-base` is refused, never deleted. A reset whose clone fails after the delete returns nonzero for a one-shot re-register while the `--watch` loop stays alive and its next cycle clones the VM back from the base. What is not included: the base is never upgraded — clones get OS updates through the in-guest maintenance, and VM settings changes need a reinstall ([#289](https://github.com/i2Dev-com/homefield/issues/289), [#297](https://github.com/i2Dev-com/homefield/issues/297)).
- Fleet demand scaler (`homefield fleet watch`, [#291](https://github.com/i2Dev-com/homefield/issues/291), part 3 of the #286 automatic fallback): when queued jobs (queued and in-progress runs alike — a matrix run is in_progress while the rest of its jobs are still queued) have waited longer than a threshold while every Running VM on the Mac is busy, the scaler boots — or creates — one spare VM registered like the runner that serves the queued label (same url, label and group, same CPU and RAM (converted to the numeric GiB limactl create takes), the primary's saved extra apt packages, `--auto-route` when the primary has the fallback on; a primary that carries provisioning hooks the install flag cannot copy is not auto-created — the runbook's manual path is named instead), so GitHub hands it the queued jobs with no routing change; after an idle cooldown with no job it is stopped again through the real `stop` (which refuses under a live job, so the cooldown is proven idle), never deleted, and the next demand spike boots it in seconds. The tick stands down while a sleep/wake run is in progress (one owner per VM at a time), refuses to create past a fleet-size cap (`HOMEFIELD_SCALE_MAX`, default 4) and the runbook's CPU/RAM budget ("Scaling on one Mac", applied to every VM on the Mac including stopped ones), and is fail-safe in the same direction as the rest of the fallback: a VM that cannot be asked whether a job is running, a queued-run lookup that cannot be asked, or a size that cannot be proven scales nothing and says so. The route-watcher LaunchAgent (part 2) drives the ticks — a second loop runs one `fleet watch --max-ticks 1` tick per `HOMEFIELD_SCALE_INTERVAL` seconds (default 60), bounded by `HOMEFIELD_SCALE_TICK_BUDGET` (default 30 min) and killed by a sleep notification — and it can also be run by hand. The scaler's records live in the route-watcher subdirectory of the state directory (`scale`, `scale-state`), `fleet status` prints the last tick's result, and the queued-run lookup is host-agnostic (#287), so a GHES registration is scaled like a github.com one.

### Fixed

- `uninstall` and `reset` delete the reset base VM with the runner ([#297](https://github.com/i2Dev-com/homefield/issues/297)): a `--reset-vm` install leaves `<instance>-base` behind (stopped, unregistered) as the source every later reset clones from, and until now removing the runner VM left it on Lima's disk (~2 GiB). Both commands now take it with the VM, but only when it carries the HomeField reset-base marker — an ordinary runner that happens to be named `<instance>-base` is never touched (the same rule `vm_instances`' exclusion and install's base replacement follow), and `--keep-vm` keeps the base with the VM. A base that cannot be deleted is reported with the hand command: `reset` fails its cleanup, `uninstall` warns and finishes. When the runner VM is already gone — a base a previous reset could not delete, or one a failed re-register clone left behind — `reset` removes the orphaned base on its own, so a retry cleans it up. The base is still never upgraded, by decision: provisioning or VM settings changes reach it by uninstalling and installing again with `--reset-vm`.

### CI

- Self-hosted runner comparison matrix in [`README.md`](README.md#alternatives): compares HomeField against stock macOS runners and local runner apps (`Codemany`), bare-metal/SSH CLIs (`gh-runnerctl`), Docker runner wrappers, macOS VM runners (`Tart` / `Cirrus`), and cloud/Kubernetes autoscalers (`ARC`, `runs-on`, `garm`) using scannable `✅`/`❌` cells across isolation, explicit hosted-switch fallback, workflow routing guard (`--guards` vs simple mode), token hygiene, daily cleanup/ephemeral mode, Rosetta `amd64` support, and areas where other tools do more or HomeField roadmap items ([#231](https://github.com/i2Dev-com/homefield/issues/231), [#14](https://github.com/i2Dev-com/homefield/issues/14), [#285](https://github.com/i2Dev-com/homefield/issues/285), [#286](https://github.com/i2Dev-com/homefield/issues/286), [#287](https://github.com/i2Dev-com/homefield/issues/287)) apply.

- Docs-only fast path in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) and `tests/release-refs.sh`: when a pull request or push modifies only Markdown or `docs/assets/*` files, CI skips `shellcheck`, `ruff`, and the non-doc shell suites and runs `actionlint` plus `tests/release-refs.sh` (which now also pins the canonical `runs-on` expressions in `README.md` and `docs/adopting.md`).

- The test suites run in a bounded worker pool instead of one by one ([#293](https://github.com/i2Dev-com/homefield/pull/293)): `tests/run-suites.sh` (also the local way to run everything) keeps the machine's CPU count suites in flight, capped at 8, and prints each suite's output in order, so CI's test phase takes roughly the slowest few suites rather than their sum (the macOS job was ~14 minutes; the suites are process-spawn bound and sum to ~7 minutes sequentially). `TEST_CONCURRENCY` overrides the pool size.

- No retest on main when the tree was already tested: a push to main that is a squash merge whose tree is byte-identical to the pull request head this workflow already tested green (the PR branched from the commit that was main when it merged) skips the run - re-running the suites on the same bytes can only catch runner flakiness. When main moved after the PR was tested, the pushed tree is a combination no PR run has tested and CI runs as before; direct pushes and any lookup failure also run. The gate is the new `already-tested` job in [`.github/workflows/ci.yml`](.github/workflows/ci.yml), which needs the workflow's new read-only `pull-requests` and `actions` permissions.

## v0.5.4 (2026-11-18)

Bumps the patch from v0.5.3, and it is compatible for consumers: the routing
expression, guards, defaults, and options are unchanged, so workflows passing
`routing-guard@v0.5.3` pass `@v0.5.4` as well. Highlights include multi-VM
fleet mode (`homefield fleet`), opt-in ephemeral runners (`--ephemeral` and
`homefield re-register`), self-update (`homefield update` and scheduled auto-update),
VM warm-up checks, persisted loopback probe state in `status`/`diagnose`,
GitHub App auth in `homefield adopt`, VM image pre-fetch in `preflight`, the
`buildx-rosetta` preset, a Homebrew tap formula (`formula/homefield.rb`), the
security audit invariant map, tag-protection ruleset guidance, the cost
calculator (`tools/cost.py`), a one-PR demo guide, and a `gh >= 2.81` version
floor. To upgrade, run `homefield update` (for `install.sh` installs) or re-run
the README one-liner to update the host tool, and run `homefield upgrade` on
existing VMs to pick up the updated guest provisioning, warm-up check, and
mount-count helper. Consumers of the routing guard can bump
`routing-guard@v0.5.3` pins to `@v0.5.4` at their leisure.

### Added

- Multi-VM fleet mode (`homefield fleet`, [`bin/cmd-fleet.sh`](bin/cmd-fleet.sh), [`bin/homefield`](bin/homefield), [`bin/cmd-install.sh`](bin/cmd-install.sh), [`docs/runbook.md`](docs/runbook.md), [`docs/cli.md`](docs/cli.md), `tests/fleet.sh`, [#255](https://github.com/i2Dev-com/homefield/issues/255)): adds `homefield fleet [status|start|stop] [--json]` for fleet-wide status tables/totals and start/stop sweeps across all HomeField VMs on one Mac, plus a non-blocking CPU/RAM budget warning when creating an additional VM.
- Ephemeral runner mode (`--ephemeral` and `homefield re-register`, [`vm/provision.sh`](vm/provision.sh), [`bin/cmd-install.sh`](bin/cmd-install.sh), [`bin/homefield`](bin/homefield), [`bin/lib/vm.sh`](bin/lib/vm.sh), [`docs/security.md`](docs/security.md), [`docs/runbook.md`](docs/runbook.md), [`docs/cli.md`](docs/cli.md), `tests/ephemeral.sh`, [#254](https://github.com/i2Dev-com/homefield/issues/254)): opt-in one-job-per-registration mode (`config.sh --ephemeral`) with host-driven token refresh (`homefield re-register [--watch]`) piped on stdin and visible offline reporting in `homefield status` on failure.
- VM warm-up check in `provision.sh` and `install`/`setup` ([`vm/provision.sh`](vm/provision.sh), [`bin/cmd-install.sh`](bin/cmd-install.sh), [`docs/runbook.md`](docs/runbook.md), `tests/warm.sh`, `tests/setup.sh`, [#251](https://github.com/i2Dev-com/homefield/issues/251)): verifies Docker daemon responsiveness, runner service health, and armed cleanup/maintenance timers (`homefield-cleanup.timer`, `homefield-maintenance.timer`), surfacing the warm-up verdict in `homefield setup`'s summary.
- Scheduled update checks and opt-in auto-update ([`bin/cmd-update.sh`](bin/cmd-update.sh), [`bin/homefield`](bin/homefield), `tests/update.sh`, [`docs/cli.md`](docs/cli.md), [`README.md`](README.md), [#234](https://github.com/i2Dev-com/homefield/issues/234)): adds `homefield update --auto` (governed by `HOMEFIELD_AUTO_UPDATE=off|notify|patch`, `HOMEFIELD_UPDATE_INTERVAL`, and `HOMEFIELD_AUTO_UPDATE_MINOR`) and `homefield update --schedule install|remove|status` to manage a macOS LaunchAgent (`com.homefield.update`). Busy VMs and un-opted minor bumps skip cleanly in `--auto` mode.
- `homefield update` command ([`bin/cmd-update.sh`](bin/cmd-update.sh), [`bin/homefield`](bin/homefield), `tests/update.sh`, [`docs/cli.md`](docs/cli.md), toward [#234](https://github.com/i2Dev-com/homefield/issues/234)): detects, downloads, idle-gates, applies, and verifies updates for `install.sh`-managed installs (`--check` for read-only checks, `--allow-minor` to opt into minor/major bumps), refusing git checkouts, Homebrew installs, and busy/unreachable VMs, and rolling back with `diagnose` verification on failure.
- Surface host-loopback probe state in `status` and `diagnose` ([`bin/lib/vm.sh`](bin/lib/vm.sh), [`bin/cmd-install.sh`](bin/cmd-install.sh), [`bin/cmd-diagnose.sh`](bin/cmd-diagnose.sh), [`docs/cli.md`](docs/cli.md), [#265](https://github.com/i2Dev-com/homefield/issues/265)): `verify_loopback` persists its verdict (`loopback_state`) and the installed Lima version (`loopback_lima_version`) in the instance state file. `homefield status` / `status --json` surface the recorded state, and `diagnose` / `diagnose --json` report recorded loopback status without binding a listener on the Mac (warning on `not-verified`/`stale`/`skipped`, failing on `open`, and treating pre-existing VMs without a recorded verdict as `unknown`).
- GitHub App authentication for `homefield adopt` ([`bin/cmd-adopt.sh`](bin/cmd-adopt.sh), `tools/adopt.py`, [`docs/adopting.md`](docs/adopting.md), [`docs/cli.md`](docs/cli.md), [#250](https://github.com/i2Dev-com/homefield/issues/250)): `--app-id <id>` with `--app-key-file <path>` or `--app-key-stdin` authenticates via short-lived GitHub App installation tokens instead of interactive `gh` logins, minting RS256 JWTs via stdlib + `openssl` while keeping private key material off command-line arguments.
- VM image pre-fetch in `homefield preflight` ([`bin/cmd-preflight.sh`](bin/cmd-preflight.sh), `#252`): when prerequisites pass (on a terminal or with `--prefetch`; skipped by `--no-prefetch` and during `setup`/`install`), `preflight` checks Lima's download cache for `vm/lima.yaml`'s digest-pinned Ubuntu image and pre-fetches + SHA-256 verifies it when missing or stale (failures warn without blocking).
- Security audit and invariant map ([`docs/security-audit.md`](docs/security-audit.md), [`SECURITY.md`](SECURITY.md#audit-and-researcher-invitation), [`README.md`](README.md#security-model)): maps HomeField's four security invariants to exact enforcing lines and test suites, aligns with GitHub's *Security hardening for GitHub Actions* checklist, and invites independent security reviews ([#249](https://github.com/i2Dev-com/homefield/issues/249)).
- Tag-protection ruleset and SHA-pinning guidance ([`.github/rulesets/protect-release-tags.json`](.github/rulesets/protect-release-tags.json), [`README.md`](README.md#versioning), [`docs/adopting.md`](docs/adopting.md#3-add-the-guard), [`docs/security.md`](docs/security.md)): defines an importable `refs/tags/v*` GitHub ruleset blocking tag deletion, updates, and non-fast-forward moves, and explains when and why to pin `routing-guard` to an immutable 40-character commit SHA ([#240](https://github.com/i2Dev-com/homefield/issues/240)).
- Cost-savings documentation and calculator ([`docs/cost.md`](docs/cost.md), `tools/cost.py`, `tests/cost.sh`): published 2026 hosted runner rates, OS minute multipliers, break-even formula, worked example, and a zero-dependency CLI reading recent `gh` workflow runs to project monthly hosted spend and savings ([#248](https://github.com/i2Dev-com/homefield/issues/248)).
- One-PR demo workflow guide and template ([docs/demo.md](docs/demo.md)): new
  adopters can verify the local runner and routing guard end-to-end in a
  single pull request before modifying existing CI workflows;
  `tests/release-refs.sh` validates the template against `routing_guard.py`
  (and `actionlint`) and checks that its action pin matches the current release
  ([#253](https://github.com/i2Dev-com/homefield/issues/253)).
- A gh version floor: `homefield preflight` now requires **gh ≥ 2.81** — the
  version that added `gh auth status --json hosts` (cli/cli#11544, 2025-10-01) —
  which the account check uses; `gh api --jq` (the registration-token fetch)
  is far older. An older gh used to
  surface only mid-setup, as an opaque "could not fetch token" API error, or
  worse: the account check misread an authenticated user as logged out.
  preflight now fails before the install with `brew upgrade gh` as the fix.
  `bin/lib/github.sh` also spells out `--jq` instead of the `-q` short form.
- The `buildx-rosetta` preset: `docker buildx build --platform linux/amd64`
  on the VM ran every amd64 step through BuildKit's bundled QEMU — which dies
  under Apple's Rosetta, so Node-heavy steps segfaulted — while
  `docker run --platform linux/amd64` worked. The preset provisions a
  BuildKit image with the QEMU emulator removed, pinned by digest, so amd64
  build steps exec directly under Rosetta; the runbook's new "Building amd64
  images" section shows the builder creation a job needs
  ([#241](https://github.com/i2Dev-com/homefield/issues/241)).

- The Homebrew tap formula (`formula/homefield.rb`): `brew tap i2Dev-com/homefield && brew install homefield` installs the tool from the release tarball, with the tarball's SHA256 verified, so `brew upgrade` is the update path for the host tool (the VM upgrade stays `homefield upgrade`; [#246](https://github.com/i2Dev-com/homefield/issues/246)). The release automation in
  [`.github/workflows/tap-release.yml`](.github/workflows/tap-release.yml) updates the formula's url, version and sha256 from the release tarball on every release and commits them to the tap repository — a tap repository that does not exist yet only warns, so the formula can land in this repository first. The formula's url, version and sha256 placeholders stay in sync (checked by `tests/release-refs.sh`).

### CI

- `tests/label-rule.sh` now pins the arch dimension of the routing contract:
  every `arch` value `routing_guard.py` accepts must reach the expression's
  label list verbatim, the provisioned arch (`arm64`) must match what
  `provision.sh` registers, and a non-provisioned arch (`x64`) must not —
  so an arch value that is not a valid runner label cannot slip through both
  suites ([#259](https://github.com/i2Dev-com/homefield/issues/259)).

- Every suite now runs in CI: the workflow loops over `routing-guard/tests/run.sh`
  and `tests/*.sh` (a new suite is in CI by existing) instead of listing suites
  one step at a time — seven suites added since the list was written had never
  run there ([#236](https://github.com/i2Dev-com/homefield/issues/236)).
- Shellcheck in CI covers the `bin/cmd-*.sh` and `bin/lib/*.sh` modules and
  `vm/presets/*/*.sh`, matching the pre-PR list in CONTRIBUTING.md.
- A `macos-latest` job runs the suites under the stock bash 3.2 the host-side
  scripts target, with `/bin` first on `PATH`.

### Fixed

- Intermittent SIGPIPE / `pipefail` race in `copy_preset_hooks` and `tests/preset.sh` ([`bin/cmd-install.sh`](bin/cmd-install.sh), `tests/preset.sh`, [#274](https://github.com/i2Dev-com/homefield/issues/274)): feeds the preset hook manifest to `guest_stdin sudo tee` via here-string instead of a pipe and drains stdin in `tests/preset.sh`'s `guest_stdin` mock.
- Leftover comments, misplaced globals and one-line helpers from the
  `bin/lib/` and `bin/cmd-*.sh` split
  ([#194](https://github.com/i2Dev-com/homefield/issues/194)) are moved to
  their owning modules, interleaved doc blocks untangled and duplicate comments
  removed with no behavior change
  ([#239](https://github.com/i2Dev-com/homefield/issues/239)).
- `isolation_probe`'s mount-count logic is now factored into
  `vm/guest/homefield-mount-count` (POSIX `sh`, `set -eu` with explicit zero
  counters and conditional `pipefail` — no `grep -c` exit-status dance), and
  the `#18` loopback probe now verifies `nc -k` support and listener survival
  after the guest check, reporting `probe not verified` (and flagging the
  `homefield setup` summary line with `!`) rather than a silent `probe skipped`
  when `nc` lacks `-k` or dies early
  ([#258](https://github.com/i2Dev-com/homefield/issues/258)).
- `bin/lib/emit.sh`'s `json_str` fast-path pattern is now POSIX-clean: the
  `[:cntrl:]` class leads its bracket expression with the quote and backslash
  literals after it. The old mid-class placement worked in bash but parses the
  class as literal `[` and `:` under dash (the guest helpers' shell), and
  `tests/diagnose.sh` now pins that the pattern classifies identically under
  both shells ([#256](https://github.com/i2Dev-com/homefield/issues/256)).

- `homefield adopt --setup`'s pull request, and the workflow comments it
  writes, now link to the adoption guide at the installed release instead of
  a relative `docs/adopting.md` that does not exist in the consumer's
  repository ([#237](https://github.com/i2Dev-com/homefield/issues/237)).
- `upgrade`, `uninstall` and `reset` now take the runner out of service
  immediately after the idle check. Copying preset hooks and reading the
  saved package list, or asking GitHub whether it still has the runner, could
  take seconds to tens of seconds, and a job picked up in that window was
  cancelled by the stop ([#238](https://github.com/i2Dev-com/homefield/issues/238)).

## v0.5.3 (2026-11-10)

Bumps the patch from v0.5.2, and it is compatible for consumers: a workflow
that passes v0.5.2's check passes this one, and no guard, default or option
changed. The VM gains Rosetta
([#21](https://github.com/i2Dev-com/homefield/issues/21)): x86-64 Linux
binaries and `linux/amd64` container images run in the arm64 guest, translated
by Apple's Rosetta. The installer downloads its tarball with `curl` first, so a
public install needs no `gh`. To upgrade, run the README's one-liner again (it
replaces the installed copy, `bin/lib/` and the per-command files included) —
no `homefield upgrade` is needed, the VM is untouched. Rosetta applies to VMs
created after this change: an existing VM keeps its stored config, so recreate
it (`bin/homefield uninstall --instance <name>`, then `install` again) when a
job needs amd64. Consumers of the routing guard can bump `routing-guard@v0.5.2`
pins to `@v0.5.3` at their leisure — a v0.5.2 pin passes the same workflows.

### Added

- Rosetta in the VM: `vm/lima.yaml` sets `vmOpts.vz.rosetta` (enabled +
  binfmt, the current form — the top-level `rosetta:` key is deprecated since
  Lima 2.0). A job that needs an amd64 binary or image now works:
  `docker run --platform linux/amd64 ...` and x86-64 ELF files run as they
  are. Measured (2026-11-09): translated process spawns are ~9x native, so
  this is for the occasional amd64 job, not the default route. Requires
  macOS ≥ 13; Lima installs the Rosetta runtime itself when missing.
- The isolation probe knows the one expected host mount this adds: Apple's
  read-only Rosetta share (`vz-rosetta on /mnt/lima-rosetta type virtiofs`,
  Apple's two runtime files, writes refused). It excludes that exact line,
  once — a rosetta line at another path, a second one, and every other
  virtiofs/9p/sshfs/reverse-sshfs mount still refuse. The "no host mounts"
  claims in README, runbook and SECURITY.md now say "no host data mounts"
  with the share named.

### Changed

- `install.sh` downloads the tarball with `curl` first, from GitHub's public
  codeload endpoint — the default repository is public, so no `gh` and no
  login are involved on a public install. `gh api` moves to the fallback, so
  a private `HOMEFIELD_REPO` fork stays installable when `gh` is logged in
  with access to it. The success lines are unchanged
  (`downloaded ... with gh` names the fallback path).

## v0.5.2 (2026-11-07)

Bumps the patch from v0.5.1, and it is compatible for consumers: a workflow
that passes v0.5.1's check passes this one, and no guard, default or option
changed. The tool gains `status --json`, per-command help with an
agent-oriented CLI reference (`docs/cli.md`), the README/docs refocus, and an
update check that no longer depends on a working `gh` login; it now requires
Lima 2.3.0 — hosts on 2.0–2.2 must `brew upgrade lima` before installing or
upgrading (see below). To upgrade, run the README's one-liner again (it
replaces the installed copy, `bin/lib/` and the per-command files included),
then `homefield upgrade --instance <name>` while idle on each VM. Consumers of
the routing guard can bump `routing-guard@v0.5.1` pins to `@v0.5.2` at their
leisure — a v0.5.1 pin passes the same workflows.

### Added

- `status --json`: the status report as one machine-readable object per VM
  (instance, healthy, the VM's status, the runner and its registration, the
  GitHub listing, the service, the job, npm, the extra packages), wrapped as
  `instances`/`healthy`/`vms` for every VM on this Mac, matching the shape
  `diagnose --json` wraps its reports in. The human form is unchanged, and
  `healthy`/the exit status carry the same facts.

### Changed

- The minimum Lima is 2.3.0, from 2.0. 2.3.0 (released 2026-11-06) is the
  first stable release honouring `networkOpts.hostLoopback: false`
  (lima-vm/lima#5581), the loopback boundary `install` and `upgrade` prove
  from inside the guest; 2.0–2.2 ignored the ask and left even
  `127.0.0.1`-only services reachable. A host below 2.3.0 is refused, with
  `brew install lima` / `brew upgrade lima` as the fix, and the probe's
  "Lima below 2.3 ignores the setting" warning is gone with those versions —
  on 2.3.0 an open probe means the VM's config (recreate it, or `limactl
  edit`). This closes
  [#18](https://github.com/i2Dev-com/homefield/issues/18). A
  host-requirement bump: hosts on 2.0–2.2 need `brew upgrade lima` before
  installing or upgrading.
- The help is reorganized: `homefield --help` is now a concise overview (one
  line per command, pointers to the rest), `homefield help <command>` and
  `<command> --help` print one command's options (`install --help` is no
  longer "unknown option"), and `homefield help` remains the full reference,
  unchanged. New `tests/help.sh` pins every surface.
- `homefield version`'s update check reads GitHub's public API through curl
  alone, never `gh`: a stale or unusable `gh` login no longer turns it into
  "could not check for updates" on this public repository
  ([#216](https://github.com/i2Dev-com/homefield/issues/216)). A private fork
  set with `HOMEFIELD_REPO` cannot be read that way, and now says so instead.

### Documentation

- The README is refocused on the goal, the problems it solves and the quick
  start (292 lines, from 483); its setup detail moved to a new
  `docs/getting-started.md`, and the routing expression — the versioned
  contract — stays in the README.
- `docs/cli.md` is new: every command, option, exit code, environment
  variable and `--json` shape, organized for scripts and AI agents; the
  README links it from a new "For AI agents" section. `docs/README.md` is a
  new index of the guides.
- `docs/security.md` is new: the routing guard's contract (write the
  `runs-on` key plainly, call local reusable workflows only, keep the guard
  step able to fail) and the bypasses found so far, each with its advisory
  link, the affected versions, the release that fixed it and the pin bump
  consumers make (#201, #202). Linked from the README's Security model,
  `docs/adopting.md` step 2 and `SECURITY.md`.
- The README is trimmed to ~250 lines: the "Repository layout" section is
  gone (the intro names the three parts, and the Documentation table maps
  `docs/`), "Development" merged into "Contributing, security, license", and
  the Quick start, routing, requirements, security, cost and alternatives
  prose tightened. No facts, links, anchors or code snippets changed; the
  canonical expression and the pinned routing-guard snippet are byte for byte
  what they were, as `tests/adopt.sh` pins.

## v0.5.1 (2026-11-06)

Bumps the patch from v0.5.0, and it is compatible: a workflow that passes
v0.5.0's check passes this one, and no guard, default or option changed.
The routing checker gained `--list-unroutable` and posts `::error`
annotations in CI; the homefield tool's preset hooks are no longer
add-only (#188) — a hook a preset stops shipping is removed from the VMs
on the next provision run. To upgrade, run the README's one-liner again
(it replaces the installed copy, `bin/lib/` and the per-command files
included), then `homefield upgrade --instance <name>` while idle on each
VM. Consumers of the routing guard can bump `routing-guard@v0.5.0` pins
to `@v0.5.1` at their leisure — a v0.5.0 pin passes the same workflows.

### Changed

- `bin/homefield` is split into `bin/lib/` (presentation, state, the VM,
  GitHub) and one `bin/cmd-*.sh` per command (#194). The move is mechanical
  and byte-preserving; behavior, options and output are unchanged. The
  download carries the whole tree, so installs and updates work as before.

- The routing checker's list modes gained `--list-unroutable` (#193): the
  jobs that carry no `runs-on` at all — GitHub runs them on its
  `ubuntu-latest` default, so they stay hosted silently — one `file:job` per
  line, reusable-workflow calls excluded (their routing is the callee's).
  `homefield adopt`'s ready report prints the line ("these jobs have no
  runs-on and stay hosted on GitHub's default") from the same scan, closing
  the routing-completeness gap that only `--verify` surfaced after the
  switch.

- In GitHub Actions, the routing checker's failures are `::error` annotations
  on the workflow file and line as well as output lines (#193), so a drift
  surfaces on the pull request's diff, not only in the job log.

- The checker's simple-mode refusal for a `runs-on` that is neither
  GitHub-hosted nor accepted names both accepted expressions now (#193):
  simple mode also passes a job carrying the guarded expression, and the
  message used to show only the simple one.

- `tests/parser-parity.sh` is a new suite pinning the agreement between the
  two line-by-line workflow readers — `routing_guard.py` and `tools/adopt.py`
  (duplicated by design, `python3 -I` keeps them from sharing a module) — on
  workflows shaped to mislead a naive scan (#193): a `runs-on` line inside a
  block scalar, one in a comment, a quoted `"runs-on"` key. It records that
  adopt reads the quoted key and rewrites the job to a plain `runs-on:`, so
  the plan's output is a file the checker reads.

### Fixed

- The 2026-11 audit's hygiene sweep (#193): the checker reads workflow files
  as utf-8 with replacement, as `adopt.py` does, so a non-UTF-8 workflow
  scans the same under every locale; `report.py`'s multiplier matches
  `macOS-15` (it lowercased in `classify` but not here, so the label billed
  1× instead of 10×); `bin/homefield` reads `.homefield-ref` with the
  final-line-without-newline idiom, asks `gh api --paginate` to close its
  stdin, saves and restores the caller's globbing in `merge_packages`, hands
  `state_get`'s key to awk as data instead of into a sed program, and the
  loopback probe kills its listener on INT/TERM; provision.sh disables
  apt-daily's timers before its first apt run (a fresh VM raced it for the
  lists lock), drops the dead `sed '/^$/d'`, retries the runner tarball
  download, prints a hand-off when the post-update restart fails, wants
  Docker for the cleanup unit, gates the `chown -R` of the runner home on a
  run that replaced the binary, validates `RUNNER_NAME`/`RUNNER_GROUP`
  locally (a group name keeps its spaces), and reads a missing runner
  setting as empty instead of a traceback; `install.sh` says what to do when
  the wrapper write fails (the new copy is in place, the old one gone) and
  probes for the `setup` command with `homefield setup --exists`, falling
  back to the help text for a release that has setup but predates the
  probe.

### Changed

- The five guest helpers provision.sh used to carry as heredocs are
  `vm/guest/` files now (#189): homefield-workspace-owner, the job-started
  hook, homefield-cleanup, homefield-maintenance and homefield-memwatch are
  individually reviewable, diffable and shellcheckable, and CI lints them.
  `bin/homefield` stages the directory beside provision.sh; the uninstall
  path still stages provision.sh alone, so `ensure-service` stays
  self-contained. The two helpers the suites extracted from the heredocs are
  read as files now, and the two most subtle ones — the cleanup's
  workspace-age rule and the maintenance stop/trap/reboot dance — have a
  suite of their own, `tests/guest-scripts.sh`.

### Fixed

- The tools refuse malformed input with a message, not a traceback (#190):
  a report fixture job whose `started_at`, `completed_at` or `created_at`
  does not parse as `%Y-%m-%dT%H:%M:%SZ` (a fractional-seconds timestamp
  included) is named in a one-line refusal, like the missing fields; an
  `adopt.py guards`/`setup` directory containing a directory named like a
  workflow skips it instead of dying on the open; and
  `HOMEFIELD_MODE_RELEASE=abc` is refused as not a vX.Y.Z release where
  it was an int() traceback mid-setup.

- Preset hooks are no longer add-only (#188): `copy_preset_hooks` writes a
  manifest (`/etc/homefield/preset-hooks`, one name per line) of the hooks it
  installed, and the next copy removes the ones the current preset set no
  longer ships — a hook retired upstream had kept running as root on every
  provision run of every VM that ever got it. A hand-added hook is never
  touched (the manifest names only preset hooks), and a tampered manifest
  line is skipped, not turned into a root `rm` path.

- `route` no longer abandons the repositories after the one that failed
  (#186): a failed `CI_RUNNER` switch, a failed stuck-runs listing, a failed
  cancel, status read or re-run warns naming the repository, the state and
  the manual step, and goes on to the next repository — like every other
  multi-target command. The command's exit status is the aggregate, and a
  partial `route hosted` (some repositories switched, some not) is visible
  per repository instead of silent.

## v0.5.0 (2026-11-05)

Bumps the minor from v0.4.2, and it is breaking for consumers of the routing
guard: two workflows that passed v0.4.2's check fail from this release on —
one with a `runs-on` key carrying a tag or an anchor, one calling a reusable
workflow in another repository. Both were bypasses: a workflow written that
way reached the runner with none of the guards. Found by this repository's
code audit, verified against v0.4.2, and fixed in the checker. A workflow that
starts failing with "a tagged or anchored runs-on key" is rewritten by writing
the key plainly; one failing with "a job calling a reusable workflow in
another repository" has no guarded spelling — call a local workflow
(`./.github/workflows/<file>`) and route its jobs there. A workflow that
passes v0.5.0's check ran guarded before. Bump `routing-guard@v0.4.2` pins to
`@v0.5.0`: a v0.4.2 pin keeps passing the two bypass forms, so the pin is the
fix. The check also stops failing a matrix dimension named `runs-on` and a
`jobs:` line with a value anchor.

On a Mac with more than one HomeField VM, the commands that act on a VM now
cover every one by default (below), and `uninstall`/`reset` refuse to guess.
To upgrade, run the README's one-liner again (it replaces the installed copy),
then `homefield upgrade --instance <name>` while idle on each VM: it re-runs
the *installed* tool's `provision.sh`, so the tool has to come first for a VM
to get the staged provisioning files and the pinned AWS CLI.

### Security

- `routing-guard` fails a `runs-on` key that carries a tag or an anchor —
  `!!str runs-on: self-hosted`, `&a runs-on: self-hosted`, `&a "runs-on":
  self-hosted` are valid YAML whose key is `runs-on`, and a workflow written
  that way passed every earlier release with an unguarded job. They now fail
  with the unreadable-syntax message, like the quoted-key spellings
  (GHSA-4795-jpw2-47v2) already do.
- `routing-guard` refuses a job that calls a reusable workflow in another
  repository (`uses: owner/repo/.github/workflows/wf.yml@v1`): the called
  file is not in this repository to scan, and its jobs evaluate `runs-on` in
  the caller's context, so a remote workflow with `runs-on: [self-hosted]`
  reached the runner with none of the guards. A local call
  (`./.github/workflows/<file>`) keeps passing — the called file is scanned
  like any other. A step-level `uses:` (`actions/checkout@v4`) is not a call
  and is not affected.

### Changed

- The guard no longer fails a workflow whose `strategy.matrix` has a
  dimension named `runs-on`: the dimension is data, and the job's own
  `runs-on` line — the only line that routes — is checked as before. A
  `jobs:` line carrying a value anchor (`jobs: &jobs`) is accepted, where it
  was misread as inline jobs.
- The hosted preset's AWS CLI hook pins the version and the zip's SHA256 for
  each architecture (#187), as `provision.sh` pins the runner: the one
  root-executed download in the provisioning layer that had neither. A
  provision now installs exactly 2.39.4 from the versioned URL, skips when
  that version is already installed, and refuses a download whose digest does
  not match — the unversioned "latest" URL made every provision install
  whatever AWS had published that day. Bumping means the version and both
  digests together, documented in the hook.

### Fixed

- Three failure paths in `bin/homefield` ended the command with no message
  (#184): `adopt --setup` died silently when the downloaded workflows could
  not be read (the `${mode:-simple}` fallback on the next line was never
  reached), and the workflow-name quoting in `adopt` and `adopt --setup`, and
  the memory-log read in `memory`, ended the run with a bare `exit 1` past
  `die`. Each now prints the tool, the state and the fix, like every
  neighboring failure.

### Changed

- CI lints the Python tools (#191): `ruff check` (pinned 0.17.3, the wheel's
  sha256 verified before it is installed, as actionlint and shellcheck are)
  plus `python3 -m py_compile` over `tools/` and `routing-guard/` — the ~2,000
  lines of Python the repo's CI never linted. `ruff.toml` pins target-version
  py39 (the tools run on the host's `python3`, which macOS ships as 3.9) and
  turns TRY004 off (the ValueError sites are input validation the callers
  catch as ValueError). Two files that carried shebangs without the executable
  bit are now `+x`. And shellcheck is pinned (0.11.0, asset digest verified)
  where it floated with the runner image — the drift actionlint's pin already
  prevented for it.

- Commands that act on a VM no longer report only the `homefield` instance when
  this Mac runs several (#182): `status`, `upgrade`, `start`, `stop`,
  `diagnose` and `memory` cover every HomeField VM, in Lima's order with one
  block per instance separated by a blank line, each run as its own process so
  one failure never skips or changes the next. The exit status is nonzero when
  any of them failed; the single-VM output stays byte for byte what it was.
  `--instance NAME` (or `HOMEFIELD_INSTANCE`) narrows a command to that VM, as
  before; `install` and `setup` still create/register exactly one. A Mac whose
  only VM is under another name now reports that one instead of "VM homefield:
  not created". Instances are found by the marker line every HomeField VM's
  stored `~/.lima/<name>/lima.yaml` starts with (copied from `vm/lima.yaml`
  since v0.1.0), so other Lima VMs on a dev Mac stay out; a config edited to
  lose that header is only seen when named, and the default instance counts even
  without it because `install` creates it under that name.
- `uninstall` and `reset` never guess which VM was meant (#182): with more than
  one HomeField VM on this Mac — or its only one under a non-default name —
  they list what is there and stop until `--instance NAME` names the target,
  instead of deleting `homefield`. Nothing to undo, or exactly the default
  instance, behaves as before.
- `diagnose --json` with several VMs wraps the per-VM reports:
  `{"instances": [...], "healthy": bool, "prerequisites": [...], "vms":
  [<single-VM report>, ...]}`, each entry exactly what one VM's report holds
  minus its own prerequisites. The human form prints the prerequisites once,
  before the VM blocks. A failed prerequisite fails every run and says so.
- Options are validated once, before any VM is asked: `memory --days`,
  `upgrade`'s options and its presets fail without a per-instance repeat.

## v0.4.2 (2026-11-05)

Bumps the patch from v0.4.1: both entries are compatible. The presets are
opt-in (`--preset`), and the passwordless `sudo` adds a capability a hosted
runner already has, so no workflow that passes v0.4.1's guard fails now; one
that probes `sudo -n true` takes its hosted branch instead of a fallback and
still passes. To upgrade, run the README's one-liner again (it replaces the
installed copy), then `homefield upgrade --instance <name>` while idle on each
VM: it re-runs the *installed* tool's `provision.sh`, so the tool has to come
first for a VM to get the new sudoers rule, the needrestart drop-in and the
disabled apt-daily timers. Bump `routing-guard@v0.4.1` pins to `@v0.4.2`
before running `homefield adopt` (it counts only its own release); the checker
itself is unchanged, so a v0.4.1 pin keeps passing.


### Added

- Shipped presets close the hosted-parity gaps that adopting used to copy by
  hand (#175): `homefield upgrade --preset browsers` adds the twelve Chromium
  OS libraries on Ubuntu 24.04, and `--preset hosted` adds those plus noble's
  `gh`, `shellcheck`, `sqlite3`, `xvfb` and `rsync`, a hook installing AWS CLI
  v2 (noble has no `awscli`) and one installing Node at the major
  `ubuntu-24.04` carries. The flag also works on `install`/`setup`, is
  repeatable, and **adds** to `/etc/homefield/extra-packages` instead of
  replacing it, so a repository's earlier extras survive. Only plain
  `--packages` still replaces the list; it now warns when that drops names a
  preset installed (its hooks stay in place until removed by hand). The sets
  live in `vm/presets/`, with preset hook files copied into
  `/etc/homefield/provision.d/` and re-run on every provisioning run. Versions
  track upstream at provision time, as the hosted image rebuilds weekly; a job
  whose version matters still pins it. An unknown or malformed preset stops
  before anything is stopped or created. Compatible: opt-in only.

### Changed

- The VM's `runner` user now has general passwordless `sudo`, as a
  GitHub-hosted Linux runner does (#176): a job that installs OS packages or
  starts a service at job time (`playwright install --with-deps`, `sudo
  apt-get install ...`, `sudo systemctl ...`) no longer fails for a password.
  `provision.sh` installs a second sudoers drop-in beside the
  workspace-owner's narrow rule, validates it with `visudo -cqf` and proves it
  as `runner`, so a bad rule fails provisioning rather than a job's first
  step. It adds no reach: `runner` is already root-equivalent inside the
  guest through the `docker` group, so the VM remains the boundary. A VM
  provisioned before this gets it after updating the tool (the README's
  one-liner again) and running `homefield upgrade` while idle: `upgrade`
  re-runs the `provision.sh` in the installed tool, so the tool comes first.
  Two guards come with it, because jobs now run apt themselves. A
  needrestart drop-in (`/etc/needrestart/conf.d/50-homefield.conf`) makes a
  job's apt list the services that use an upgraded library instead of
  restarting them, and never restart the runner, whose restart killed the job
  (the #8 failure); `homefield-maintenance` still restarts the others. And
  `apt-daily.timer` and `apt-daily-upgrade.timer` are disabled, as on a hosted
  image: they held apt's lists lock at random times, and a job's `sudo apt-get
  update` fails at once on it. Maintenance refreshes the lists daily instead.
  A job that failed now passes, so this is compatible (patch). A workflow
  that probes `sudo -n true` (snapdrift's browser actions) now takes its
  `--with-deps` branch, the hosted one, instead of the pre-provisioned
  fallback: it passes, and runs `apt-get update` and an apt install in every
  job, so pre-provisioned browser libraries no longer save it that step. The
  runbook's trust, parity, browsers, failure and maintenance rows, and the
  adopting notes, follow.

## v0.4.1 (2026-11-04)

Bumps the patch from v0.4.0: the routing expression and the provisioner are
unchanged, and every change either adds a command or clarifies existing
output, so no workflow that passes v0.4.0's guard fails now. To upgrade, run
the README's one-liner again, which replaces the installed copy; the VM is
untouched, so no `homefield upgrade` is needed. Bump `routing-guard@v0.4.0`
pins to `@v0.4.1` before running `homefield adopt` (it counts only its own
release); the checker itself is unchanged, so a v0.4.0 pin keeps passing.

### Changed

- Docs only: the runbook now compares what the VM has with a hosted runner
  before "Adding tools" — privileges, apt packages, CLI tools, browsers,
  languages, architecture, state between jobs, versions — pinned to
  `ubuntu-24.04`, the release the VM runs, because `ubuntu-latest` is moving
  to 26.04. A new failure-modes row resolves a job that fails on a job-time
  `sudo` install (`playwright install --with-deps`) to the new "Browsers"
  recipe. That recipe gives the noble `t64` library names, the fact that
  `libnss3`, `libnspr4`, `libdrm2` and `libxkbcommon0` come with the Lima
  image, and the sudo-less install that a job can use once they are there.
  "Adding tools" also says noble has no `awscli` apt candidate, so the AWS CLI
  v2 bundle comes in by hook (#169), and `docs/adopting.md` step 1 points at
  the table. No routing or behaviour change (#170).
- `adopt --setup` no longer dies with a bare `gh: Not Found (HTTP 404)` when
  gh's active login cannot write `.github/workflows/`: the `workflow` scope of
  a classic PAT is checked before the branch is created and a missing one
  stops the run with `gh auth refresh -h github.com -s workflow` (#165). A
  token whose scopes GitHub does not report (fine-grained, App, an env-var
  `GITHUB_TOKEN`/`GH_TOKEN`) cannot be checked, and the write's own 404 then
  names the likely cause. `gh auth status` scopes are read with the spaces
  GitHub reports them with stripped, so the `admin:org` preflight matches
  whichever order they come back in.

### Added

- `homefield start`: boots a stopped VM, then reports whether its runner is
  taking jobs — registered, its service running and GitHub listing it online.
  Booted and online are separate facts: it exits 0 only when GitHub lists the
  runner `online`, names the fix for each state that keeps it from serving
  jobs otherwise, and never reads a VM, guest or GitHub answer it could not
  get as healthy.
- `homefield stop`: stops the VM, so its runner takes no jobs until it starts
  again. It refuses while a job is running (stopping would cancel it) and
  when the VM cannot be asked whether one is; stopping an already-stopped VM
  is not an error.
- `diagnose` names `bin/homefield start` as the fix for a stopped VM, where
  it named `limactl start` before.

## v0.4.0 (2026-11-04)

Bumps the minor from v0.3.2: `homefield adopt --setup` now routes a
repository without a guard with the simple expression unless `--guards` is
given (a default change, though no workflow that passes v0.3.2's guard fails
now — the simple-mode check accepts both shapes). Output colors are off when
it matters — piped or captured — so nothing reading homefield's output
changes. To upgrade, run the README's one-liner again, then `homefield
upgrade` on each runner. Bump `routing-guard@v0.3.2` pins to `@v0.4.0`:
`homefield adopt` counts only its own release.

### Added

- Severity colors: `OK`/`WARN`/`FAIL` markers and summaries (preflight,
  diagnose), the summary lines (adopt), warnings and errors print green,
  yellow and red when the output goes to a terminal. Piped output stays
  plain byte-for-byte, so scripts, `grep` and the test suites see exactly
  the old text; `HOMEFIELD_COLOR=always` colors a pipe anyway, `NO_COLOR`
  turns color off everywhere, and `--color=never` (a global option, accepted
  before or after the command) beats the variable. A colored marker still
  carries its plain word, so `--color=never` output is identical to
  v0.3.2's.
- Simple `runs-on` mode: the one-clause expression
  `${{ vars.CI_RUNNER == 'local' && 'homefield-ci' || 'ubuntu-latest' }}`
  whose only guardrail is the `CI_RUNNER` switch (which stays the rollback,
  `homefield route hosted`). It routes every event, so it is for a private
  repository whose every contributor may use the Mac. `homefield adopt
  --setup` writes it for a repository without a guard; `--guards` opts into
  the guarded multi-clause expression, and a guard already in the repository
  keeps its own shape either way. The guard learns `--mode`/`mode: simple`
  (its default `guards` keeps every existing step byte for byte); in simple
  mode it also accepts the guarded expression, so a repository can move
  between the shapes or mix them, and it refuses `events`/`dependabot`
  (there), which would have no effect — every event routes. Until the
  release carrying simple mode is cut, `adopt --setup` and `guard-snippet`
  refuse it: the guard step they write pins this copy's release, whose
  checker has no `--mode` and would fail the workflows on their first pull
  request; `--guards` is the way until then.

### Fixed

- The files `bin/homefield` stages into the guest for the guest to run as
  root — `provision.sh` (provisioning, and the restore `uninstall`/`reset`
  fall back on) and the preset hooks — are staged through a per-run private
  directory (#185): `mktemp -d`, 0700, owned by the login user, with a name
  no live job can guess, instead of fixed `/tmp/provision.sh` and
  `/tmp/homefield-preset-<name>` paths. The guest's `runner` user cannot read
  what is staged, and the copy and the run no longer depend on how Lima's
  agent treats a pre-planted path. `HOMEFIELD_STAGE_DIR` pins the directory
  for the suites. A directory left behind by a killed run is harmless.

- `adopt`'s verify step no longer re-runs the routing guard's own run: after
  `adopt --setup` the newest `pull_request` run is often the guard
  workflow's, which is hosted by design, so the check always ended in the
  hosted warning whatever the routing does (seen adopting a personal
  repository). It now re-runs the newest `pull_request` run of any other
  workflow; if the only `pull_request` run is the guard's, it says so and
  points at opening a pull request on the repository instead.

## v0.3.2 (2026-11-03)

Compatible with v0.3.1 (workflows unchanged). To upgrade, run the README's
one-liner again, then `homefield upgrade` on each runner: re-provisioning
brings an existing runner the loopback probe's verdicts (which only prove
closed on Lima ≥ 2.3.0, not a stable release yet) and the memory sampler's
boot column. Bump `routing-guard@v0.3.1` pins to `@v0.3.2`: `homefield adopt`
counts only its own release.

### Added

- `homefield setup` now carries on after the routing pull request is merged:
  the offer at the end of a fresh setup runs `homefield adopt --repo
  <owner>/<repo> --setup --wait`, so after the pull request is opened it waits
  for your merge and then adds the repository to the runner group and switches
  it on, in the same run (Ctrl-C is safe). The question reads `Open the routing
  pull request for <owner>/<repo> now, and carry on once you merge it? [Y/n]`,
  and the command printed for a declined offer carries `--wait`. `adopt --wait`
  has two new exit statuses so that `setup` can tell the cases apart: 4 when
  the pull request is open and not merged (the wait timed out, it was closed
  without a merge, or five reads in a row failed) and 5 when it was merged but
  the routing check, the group access or the switch then failed. Anything
  before the pull request exists still exits 1, as does every run without
  `--wait`; Ctrl-C and SIGTERM stay 130 and 143. `setup` still exits 0 when
  `adopt` fails (the runner is set up) but now says which case it was: no
  `--setup` retry line once the pull request exists, as its branch would make
  `--setup` refuse, and for a merged one the plain `homefield adopt --repo
  <owner>/<repo>`, with the `--label` and `--group` the runner was registered
  with (adopt's own "run this after the merge" lines and the routing pull
  request's body keep the ones you passed too). After Ctrl-C `setup` says `adopt` was
  interrupted (what it printed says how far it got) and exits 130, as you
  cancelled. A compatible change.
  [#156](https://github.com/i2Dev-com/homefield/issues/156)
- `homefield adopt --verify | --no-verify` — `docs/adopting.md` step 6 (open
  a run, read the *Runner name*) done by `adopt` itself. After a switch that
  happened, or a `CI_RUNNER` that was already `local`, it offers to re-run the
  repository's latest pull-request run and reports, one line per job, where
  each landed: on the local runner (with its name), on a GitHub-hosted runner
  (a warning: the job stays hosted by design, or the routing did not take
  effect for it), or still waiting for a runner when the time (about three
  minutes) runs out, with a pointer to the runbook's failure modes. A job that
  failed on the local runner points at the toolchain-gap advice. A job counts
  as local by the labels it asked for, read from the jobs API, so it works from
  any machine, and only jobs of the new attempt count. While the run is going
  it keeps looking until a job with the routing label is listed (a job in a
  reusable workflow that needs another job may not be listed until that one is
  done), and it says when the run is still unfinished, so the list may not be
  complete. On a terminal it asks
  first (`[y/N]`, the default is no, since the re-run uses CI minutes);
  `--verify` skips the question, `--no-verify` never asks or touches a run,
  and giving both is an error. Without a terminal and without `--verify` it
  asks nothing and prints the two `gh` commands to do it by hand. It is not
  offered with `--dry-run` or `--no-switch`. A repository with no pull-request
  run yet, or whose latest run is still running, is told so and nothing is
  re-run; a `gh` error is reported as "could not verify". `adopt` exits 0
  whatever it finds. The closing "still by hand" line names only what remains
  (tools the jobs lack, recording the setup) when the check ran.
  [#149](https://github.com/i2Dev-com/homefield/issues/149)
- `homefield setup` offers to open the routing pull request at the end of a
  fresh setup, on a terminal, so the next command is not left to be typed. A
  repository-scoped registration (a personal account, or a repository URL)
  asks `Open the routing pull request for <owner>/<repo> now? [Y/n]`; an
  organization asks which repository to route first (a name, meaning
  `<org>/<name>`, or `owner/repo`; Enter skips, and text that is not a
  repository name runs nothing). Yes runs `homefield adopt --repo <owner>/<repo>
  --setup`; `n`, Enter at the organization question and end of input skip it
  with a line naming the command for later. Nothing is created on GitHub
  without the answer, and `adopt` keeps refusing public repositories and
  needing write access. If `adopt` fails, its message is shown, `setup` still
  exits 0 (the runner is set up) and prints the command to run again. Without a
  terminal, on an upgrade of a registered instance, and for `install`, nothing
  changes. A `--label` or `--group` given to `setup` goes along to `adopt`
  (and into the printed commands), so the pull request routes on the label the
  runner carries.
  [#148](https://github.com/i2Dev-com/homefield/issues/148)
- `homefield setup [install options]` — the first-time setup in one command.
  It runs `preflight` first and, if any check fails (a warning does not count),
  exits 1 saying so before creating or touching anything: no VM, no runner
  group, no registration, no state file, and no GitHub write. Then it runs
  `install`'s steps and ends with a summary instead of `install`'s advice: a
  check mark line each for the VM (created, or already there), the isolation
  check, the runner group, the registered runner (name and id) and the runner
  online with its labels, and a `!` line for what needs attention (a group wider
  than recommended or not checked, a runner not online within the wait or whose
  group could not be confirmed); a `!` does not change the exit status, which
  stays 0 once the runner is registered. The next steps follow: route a
  repository with `homefield adopt --repo <owner>/<repo>`, the guide
  (`docs/adopting.md`), the advice for the group's state, and the repositories
  that can use the runner now (group access, not `CI_RUNNER`: an organization's
  selected group is listed, or said to be empty or not listable; a repository or
  personal registration names its repository; Default, wide and unchecked groups
  say why there is no list). On an instance that is already registered it
  upgrades it, like `install`, and prints a shorter summary. `install` is
  unchanged (its output is byte for byte what it was) and stays the lower-level
  command and the upgrade path. `install.sh`'s closing hint, and its advice for
  an unfinished setup, name `homefield setup` when the release it installed has
  that command, and `homefield install` for an older one (the default is a
  pinned tag). The one-liner hands over to `homefield setup` the same way, so
  its preflight is strict: a missing gh, python3 or Homebrew stops it before the
  VM is created.
  [#129](https://github.com/i2Dev-com/homefield/issues/129)
- `homefield reset [--keep-vm] [--keep-group] [--remove-tool]` rolls back a
  complete or half-finished install of one instance (a failed `install`, an
  `uninstall` that stopped partway, a VM deleted by hand), and is a no-op that
  exits 0 when there is nothing to undo. It lists what it will do and asks
  `y/N` (`HOMEFIELD_YES=1` answers yes; without a terminal and without it, it
  stops and changes nothing), refuses while a job is running (checked again
after the confirmation, as the runner stays online meanwhile), deregisters the
  runner (only the VM's copy of the registration when GitHub no longer lists
  it), deletes the VM, and deletes the runner group when this install created
  it, ending with a report of what was removed, kept or failed. The group is
  deleted only if it is not Default, GitHub still lists it with the recorded id
  and name, no runner other than this one is in it (deleting a group moves its
  runners to Default) and `--keep-group` was not given. To know the group is
  its own, `install` now records a created group in a per-instance state file,
  `~/.local/state/homefield/<instance>.state` (`HOMEFIELD_STATE_DIR`), before it
  creates the VM; a group that already existed is never recorded or deleted.
  Unlike the issue's step 4, the wrapper script and install directory are
  shared by every instance, so removing them is opt-in with `--remove-tool`,
  and then happens last, only when every other step worked.
  `uninstall` is unchanged. See `docs/runbook.md`, "Rolling back a failed
  install".
  [#127](https://github.com/i2Dev-com/homefield/issues/127)
- `homefield diagnose [--json]` — one read-only report for "why is my CI not
  running": the VM (created, Lima status, isolation), the runner (registered
  name and id, whether GitHub lists it online or offline and busy or idle,
  service, runner version, extra packages, npm state), the runner group
  (exists, selected or all repositories, public repositories allowed, which
  repositories; "n/a" for a repository-scoped registration) and the
  prerequisites `preflight` checks, ending in a "Summary:" of healthy or each
  problem with its fix command (see `docs/runbook.md`, "Failure modes"). Exits
  0 when healthy and 1 on any problem. `--json` prints only JSON on stdout
  (`healthy` and a `problems` array), built without jq or python3. It never
  starts or stops the VM, registers or changes the runner, or writes to
  GitHub; the checks inside a stopped VM are skipped and said to be.
  `preflight` and `status` output is unchanged.
  [#126](https://github.com/i2Dev-com/homefield/issues/126)
- `homefield install` finds out whether the URL's owner is a personal account
  or an organization before the token, group and name steps, for an owner URL
  and now also a repository URL (with `gh`, else the public API), and says
  which it found. A personal account skips the runner group entirely
  (`GROUP_STATE=personal`), prints GitHub's limit (no account-wide runners, so
  each repository registers on its own) and HomeField's (one VM per
  registration until
  [#14](https://github.com/i2Dev-com/homefield/issues/14), so each repository
  needs its own `--instance`), and ends with advice that the runner serves
  only that repository. Given only a personal account's owner URL, it asks
  for the repository on a terminal, and without one stops naming
  `--url https://github.com/<you>/<repo>`. `--personal` and `--org` force the
  mode and skip the lookup (the API unreachable, or a token that cannot see the
  account); both together is an error. A repository URL whose owner cannot be
  looked up still works, with a note; an owner URL that cannot is still
  refused, now naming the two flags. `--group` on a personal account is
  ignored with a message, as it already was for a repository URL. A
  compatible change.
  [#125](https://github.com/i2Dev-com/homefield/issues/125)
- `homefield adopt --setup --repo <owner>/<repo>` opens a pull request that
  writes steps 1–4 of `docs/adopting.md` instead of waiting for them: every
  job of a workflow that runs on `pull_request` and asks for a GitHub-hosted
  image gets the canonical `runs-on` expression (with a comment pointing at
  the guide), the routing guard lists exactly those jobs — its `jobs:` block
  where a guard already runs on pull requests, otherwise a new
  `.github/workflows/homefield-routing.yml` — and every cache key built from
  `runner.os` without `runner.arch` in those files gains
  `${{ runner.arch }}`. `--jobs` routes only the listed jobs; a workflow
  whose file name holds a space or a comma is never routed (a guard's
  `jobs:` list cannot hold it). Jobs already carrying the expression stay in
  the guard's list whatever `--jobs` says; a guard this copy does not
  recognize, or one set to `arch: x64`, is refused before anything is staged.
  The staged files are checked with
  `routing_guard.py` before anything is sent, the run
  exits 1 with "nothing to route" when no job qualifies, a guard set to
  `arch: x64` is refused (the VM is arm64), and neither the
  runner group nor `CI_RUNNER` is touched: after merging, plain
  `homefield adopt` (step 5) switches the repository on. Needs `gh`,
  `python3` and write access to the repository; needs no VM.
  [#124](https://github.com/i2Dev-com/homefield/issues/124)
- `homefield adopt --repo <owner>/<repo> --setup --wait` waits for the pull
  request `--setup` opens to be merged and then carries on in the same run
  with what a plain `homefield adopt` does (it reads the repository and its
  workflows again, runs the checks, adds the repository to the runner group and
  sets `CI_RUNNER=local`), instead of leaving you to come back and run it. The
  merge stays yours: nothing is added to the group or switched while it waits,
  and a merged pull request whose routing does not pass stops the run with the
  usual "not switched". It reads the pull request every 10 seconds and says
  once a minute that it is still waiting. A pull request closed without a
  merge, or still open after `--wait-timeout <minutes>` (a whole number, default
  60), ends the run with exit 4 and the command to run after the merge; a
  failed read is tried again, five in a row end the run. Ctrl-C or SIGTERM
  prints that command, exits 130 or 143 and leaves the pull request and its
  branch alone. `--wait` without `--setup` and `--wait-timeout` without
  `--wait` are errors, and with `--dry-run` `--wait` has nothing to wait for.
  Plain `homefield adopt` stays the way to pick up by hand. A compatible
  change. [#147](https://github.com/i2Dev-com/homefield/issues/147)
- The VM now asks Lima to stop mapping the Mac's loopback into the guest
  (`networkOpts.hostLoopback: false` in `vm/lima.yaml`, from
  [lima-vm/lima#5581](https://github.com/lima-vm/lima/pull/5581)). Only
  Lima ≥ 2.3.0 honours it — not a stable release yet; Lima 2.0–2.2 warn
  "unknown field" and ignore the line — so `install` and `upgrade` prove the
  state from inside the guest instead of trusting the config: a throwaway
  listener on the Mac's `127.0.0.1` serving a token its own connect must
  read back (so what answers is provably the probe's listener), a connect
  from the guest, and only bash's own "Connection refused" counted as
  closed (an unresolved name shares the exit status and is treated as
  unproven). Closed is
  logged, open warns with the way to close it (and stops the run only when
  the VM's own config asked for the block and the Lima is new enough to
  honour it), and an unprovable probe never reads as closed. Existing VMs
  keep the documented exposure until 2.3.0 is stable and their config is
  updated (`docs/runbook.md`, "Host loopback exposure").
  [#18](https://github.com/i2Dev-com/homefield/issues/18) stays open until a
  stable Lima closes it for everyone.
- `homefield preflight` — a pre-install readiness check. Verifies macOS,
  Apple Silicon, Lima ≥ 2.0, gh (the active account, by login and scope; an App
  token reports no scope, which is fine), python3 and Homebrew; exits 0 when all
  pass, 1 otherwise (with exact fix commands). `install` prints it first and
  gates on its own subset — macOS, Apple Silicon, Lima. See `homefield help` and
  [`docs/runbook.md`](docs/runbook.md).

### Fixed

- `homefield adopt --setup` (and so `--setup --wait`, and the offer at the end of
  `homefield setup`) now says where things stand on Ctrl-C or SIGTERM in every
  phase, not only while it waits for the merge, and exits 130 or 143 each
  time. Before the pull request was opened it takes back the branch it made and
  says nothing was switched; while the pull request is being opened it says the
  pull request may exist and leaves the branch (deleting it would close that
  pull request), saying how to delete it if there is none; after the merge it says the group access and `CI_RUNNER` may
  or may not be done and to run `homefield adopt --repo <owner>/<repo>` again
  (safe to repeat); during `--verify` it says the repository is routed, only
  the optional check was cut short, and prints the commands to check by hand.
  Before, a signal outside the wait ended `adopt` with no word and, before the
  pull request existed, left the branch behind, and under `homefield setup`
  could end setup without its note. A second signal while it reports no longer
  prints the note twice and ends the run at once, with the first signal's
  status (so a hung cleanup call can be aborted), the call that creates the
  branch is covered by the cleanup too, and `--verify` stops between reads at
  once instead of after the pause. `kill` sent to `homefield setup` alone no longer leaves the
  `adopt` it was running waiting for the merge for up to an hour: that `adopt`
  stops, saying setup ended, at its next check, within one poll interval (10
  seconds by default; a step already in progress finishes first).
  [#158](https://github.com/i2Dev-com/homefield/issues/158)
- A first run no longer dead-ends on `gh`. `install.sh` now asks one question
  for everything Homebrew has to install, naming the commands it will run:
  Lima (missing, or older than 2.0) and gh (missing), and `HOMEFIELD_YES=1`
  installs both. Lima stays required, with the same failures as before; gh
  never fails the installer: declining, no terminal without `HOMEFIELD_YES=1`,
  no Homebrew or a failed `brew install gh` just goes on, and `homefield setup`'s preflight reports it with its
  fix command. A Mac with no Homebrew and no Lima is now told so before
  anything is downloaded or written. On a terminal, `homefield setup` offers
  `gh auth login -h github.com` when gh is installed but not logged in and no
  other check fails, before its preflight report, then runs the preflight;
  declining, end of input, a login that does not finish, or no terminal leaves
  the same failed check as before. It is not offered when another check fails
  too, when gh cannot answer the login question, or when `GITHUB_TOKEN` or
  `GH_TOKEN` is set (gh uses it instead of the stored login). `preflight`, `diagnose` and `install` do not offer the login,
  and what preflight prints is unchanged. A compatible change.
  [#146](https://github.com/i2Dev-com/homefield/issues/146)
- `homefield install` now confirms the runner group an organization's runner
  landed in. After the runner shows online it asked GitHub's runner list for
  `runner_group_id`, a field that list never returns, so the check silently
  fell back to the plain `is online: labels ...` line. It now asks each runner
  group which runners it holds and matches the runner's id, printing
  `group <name>`, or `group <name> (expected <group>)` when it landed
  elsewhere; when the groups cannot be listed, or the runner is in none, it says
  that instead of assuming the expected group. A repository's runner has no
  group and is unchanged. `diagnose` shares the lookup. The tests no longer
  fake a `runner_group_id`, and apply the code's real `--jq` filters to
  API-shaped JSON (#141).

### Changed

- Docs only: the README's Quick start now opens with what you need (an Apple
  Silicon Mac that stays awake, the VM's memory, disk and CPU, private
  repositories, org-owner rights, and `--group Default` on the Free plan) and
  ends with "Later": another repository (`homefield adopt --setup --wait`),
  another runner or Mac (answer `n` to the routing-pull-request offer), and
  leaving. `docs/adopting.md` leads with the one-command path, and the runbook's
  "More runners" says what to answer to the offer.
- The last lines `homefield adopt` prints no longer say to "record the setup in
  the repository" by hand: `docs/adopting.md` step 7 now says the setup pull
  request and the guard's `jobs:` list are that record, and a note is only for
  why a job stays hosted.
- `homefield setup --url https://github.com/<org>` asks for the `admin:org`
  scope in the `gh auth login` it offers (`gh auth login -h github.com -s
  admin:org`), so a first-time organization user authorizes in the browser
  once, not again at the runner-group step. The owner is looked up first (the
  public API works before gh is logged in); `--org` and `--personal` decide it
  without the lookup. A repository URL, a personal account and a run with no
  `--url` yet keep gh's default login, and the scope is offered later as
  before. A compatible change.
- When the directory the `homefield` command goes into is not on the PATH,
  `install.sh` now leads with the `export PATH=...` line to copy-paste into
  the current terminal ("add it now"), and only then the same line for
  `~/.zshrc` ("to make it permanent"). The old hint only described the
  `~/.zshrc` edit, which does nothing until a new terminal opens
  (#128). A bin dir already on the PATH still gets no hint.
- `homefield install` reports progress while waiting for the runner to show
  online on GitHub: a line every 15 seconds (`waiting for <name> (up to 90 s,
  waited 15 s)`), so the ~90 second poll is never silent. No line is emitted when the
  runner appears online before the first report (#130). The wait and its
  progress lines are configurable through `ONLINE_WAIT_TRIES` (default 18),
  `ONLINE_WAIT_INTERVAL` (default 5) and `ONLINE_PROGRESS_CYCLES` (default 3)
  in the environment.

## v0.3.1 (2026-10-29)

Compatible with v0.3.0 (workflows unchanged; a host on Lima 1.x first needs
`brew upgrade lima` — the minimum is now 2.0, below). To upgrade, run the
README's one-liner again, then `homefield upgrade` on each runner. Bump
`routing-guard@v0.3.0` pins to `@v0.3.1`: `homefield adopt` counts only its
own release.

### Added

- The job-started hook also repairs the runner's own npm (#110). A runner
  self-update extracts its new `externals.<version>/` tree with symlinks
  followed (upstream actions/runner#2094, open since 2022): npm, npx and
  corepack arrive as regular files — copies of what the link should point at —
  and every JS action that shells out to npm, such as `pnpm/action-setup`,
  dies with `Cannot find module '../lib/cli.js'`. Before every job, the hook
  relinks a file that is byte for byte the flattened artifact back into the
  link, so a job never sees the flatten; anything else is left alone. It then
  runs `npm --version` under both bundled nodes: if npm is broken in some
  other way the job fails at *Set up runner* with that message instead of a
  cryptic error in its first step. `homefield status` reports an `npm:` line.

### Fixed

- `homefield memory` counts the out-of-memory kills a young VM's first log
  row already holds, which it silently reported as zero (#91). The sampler
  writes a ninth CSV column, the epoch of the current boot (`btime`; `0`
  means unknown). The whole counter counts — first retained row, or a boot
  that changed between rows even when its value did not fall — only when
  that boot is known and began inside the window; the window's epoch is
  derived from the rows' own timestamps (the VM's timezone), not the host's;
  kills under a boot that predates the window span its start and stay
  uncounted rather than guessed; same boot, the difference as before. Old
  8-column logs keep the counter rule, first row uncounted; a mid-upgrade
  day mixes both widths safely.
- `homefield status` no longer stalls on a dead network while asking GitHub
  whether it still lists the runner (#103). `gh` has no timeout flag and a
  black-holed connect can take ~75 s on macOS, and `status` is what the
  runbook says to run when a runner looks offline. The ask now runs in the
  background and is killed after 15 s (`HOMEFIELD_GH_TIMEOUT`), reported as
  `github: not checked (timed out ...)`; the service, job and version lines
  still come from the VM. `upgrade` and `uninstall` bound the same ask.
- `homefield adopt` reads the routing-guard step's `arch` and refuses one
  whose `arch:` is anything but `arm64`, the VM it sets up. Before, it checked
  every workflow against `arm64` whatever the step said: an `x64` guard step
  with matching `x64` expressions was reported as failing with nothing routed
  although CI passed, and an `amd64` one as ready although the guard refuses
  that value in CI. The guard check now runs with the step's own `arch`, so
  what adopt reports is what CI runs (#105).
- `homefield report` refuses incomplete fixture input with a message instead
  of a traceback: a fixture file that is missing, not JSON, or not keyed by
  repository, and jobs without a name or a created_at — fields the live API
  always supplies. Rows and totals share one queue-wait computation, so a
  total can no longer disagree with the sum of its rows. `tools/adopt.py`
  names a missing workflow directory the same way (#90).

### Changed

- **The minimum Lima is 2.0 (from 1.1)**, and `vm/lima.yaml` now uses the
  `template:` locator (`base: template:_images/ubuntu-24.04`) instead of the
  `template://` form Lima 2.0 deprecated (its warning fired on every VM
  creation). The new form is documented for 2.0 and later, so the
  requirement was raised instead of version-gated; a 1.x host is refused by
  `install`/`check_host` with a `brew upgrade lima` nudge (#100).
- The personal-account limits in the docs are split into what GitHub enforces
  and what this project does (#117). README, runbook *Runner group* and
  adopting step 5 now say plainly that GitHub scopes runners to a repository,
  organization or enterprise and jobs never cross scopes — so an
  organization-registered runner can never serve a personal-account
  repository, and each such repository registers on its own — while
  one-VM-per-registration is ours, until #14 puts several runners in one VM.
- The pinned runner version is 2.338.0 (from 2.337.0), the version the
  runners self-updated to on 2026-10-23. Re-provisioning no longer replaces
  the live 2.338.0 tree with 2.337.0 and waits for the runner to self-update
  again.

## v0.3.0 (2026-10-21)

Not a drop-in for v0.2.1, by the rule above: the routing guard now refuses an
`arch` other than `arm64` or `x64` (below). A workflow that leaves `arch` out,
or passes `arm64` or `x64`, is unaffected, and the expression and its
guarantees are unchanged. To upgrade, run the README's one-liner again, then
`homefield upgrade` on each runner while it is idle, which brings in the
provisioning fixes below. Bump `routing-guard@v0.2.1` pins to `@v0.3.0`:
`homefield adopt` counts only its own release.

### Changed

- **The routing guard refuses an `arch` other than `arm64` or `x64`**, as
  `--print-expression`, `--list` and a check, the way it already refuses a bad
  `label` or `fallback`. A typo such as `amd64` used to become the expression
  the guard enforced, so every job carrying it passed and then waited for a
  runner with that label, and a value with a quote in it added labels of its
  own. A workflow that passed `arch: ARM64` or any other value now fails,
  which is why this release is a minor one. `--list` and `--print-expression`
  now print a refused option on stderr, so their stdout holds only the jobs or
  the expression (#87).
- Restoring the runner's service has one implementation,
  `provision.sh ensure-service [--start]`, used after registration on every
  provisioning run, when a move is rolled back, and by `homefield uninstall`
  when deregistering fails. `uninstall` now copies `provision.sh` into the VM
  before it stops anything, so a VM provisioned by an older release gets the
  same restore. A provisioning run now also enables a runner service a cut-off
  uninstall left disabled (#99).
- The runbook's *More runners* section has an *Operating several runners*
  subsection: listing every runner through GitHub's API (online, busy, runner
  version), upgrading Mac by Mac, keeping extra packages and hooks alike on
  every VM, and that GitHub removes a runner offline for more than 14 days
  (the recovery is under Fixed, #76).
- The docs are shorter. The runbook's Setup leads with the one-liner and keeps
  the manual steps under *What `install` does, by hand*; the guard rules, the
  runner-group commands and the test list each live in one place and the other
  documents link to them. The routing expression is a full copy in README and
  in the adopting guide — consumers read each standalone — and
  `tests/adopt.sh` keeps the two copies equal. Nothing about
  behaviour changed.

### Fixed

- `provision.sh` has one EXIT trap. It removes the run's temp files (the
  runner tarball, the sudoers draft and the `.env` copies) on every exit, which
  used to stay in `/tmp` after a failed download, `visudo` check or service
  start. When a run that replaced the runner binary fails after changing
  `.env`, the previous `.env` is now put back with the runner's restart, as the
  comment promised; it used to be deleted. The saved package list
  (`/etc/homefield/extra-packages`) is checked like `RUNNER_EXTRA_PACKAGES`
  before it reaches apt-get. Reading the runner's name and URL for the last
  line no longer fails a run that has finished provisioning (#89).
- `homefield` and `install.sh` refuse an instance name (`--instance` or
  `HOMEFIELD_INSTANCE`) that Lima would not accept: letters and digits with a
  single `.`, `_` or `-` between them, at most 76 characters, not ending in
  `.yml` or `.yaml`. `HOMEFIELD_INSTANCE=--help` used to reach `limactl list`
  as an option, and install.sh read its output as "the VM exists".
  `install.sh` also refuses a download whose `bin/homefield` is not
  executable, which used to install and then fail with "Permission denied"
  (#86).
- A runner GitHub removed after 14 days offline is no longer reported as
  registered. `homefield status` checks GitHub's runner list by the runner's
  id when gh can read it, prints `github: listed`, `github: NOT listed` with
  the way to register it again, or `github: not checked`, and exits 1 when it
  is not listed. `upgrade` (and `install` on that VM) refuse before anything
  is stopped instead of failing at the end; `uninstall` removes only the VM's
  copy of the registration (`config.sh remove --local`, no token), so
  `uninstall --keep-vm` then `install --url ...` registers the VM again.
  Without gh, a provisioning run that fails because of it says so. Recovery
  is in docs/runbook.md, "Operating several runners" (#76).
- `homefield upgrade` and `uninstall` no longer stop with "Unit ... not
  loaded" when `.service` names a unit whose file is gone (an uninstall cut
  off partway): there is nothing to stop, so they go on, and `upgrade`
  repairs the service. Found on a throwaway VM; before this, the repair that
  #83 describes for this state never ran (#99).
- A first registration or a move no longer leaves the runner registered with
  no service when the workspace hook's setup fails: that setup now runs before
  registration (in a move, before the old registration is removed, so the old
  runner is started again), and the service is installed straight after it.
  `homefield uninstall` now also gives the service back (unit, `.service` and
  enabled at boot) when `svc.sh uninstall` fails partway, not only when GitHub
  refuses the removal. Running `homefield install` again now repairs a service
  left half done (a unit file with no `.service`, or the reverse) instead of
  failing the same way each time (#83).
- Moving a runner now reinstalls and starts its old service if service
  uninstall or registration removal fails, while the old registration still
  exists. `install --replace` documentation now states that it removes the
  old registration before provisioning, so a
  failure in between leaves that name unregistered (#81).
- `homefield adopt` no longer reads routing-guard text inside a `run:` script
  as a guard step, which could report "routing: ready" and switch a repository
  on with no guard. A step with `label:` set to nothing (which the guard
  refuses) or its `with:` on one line (which adopt does not read) is now
  reported as a problem instead of being read as the default label or as no
  options. When listing the routed jobs fails because `routing_guard.py` does
  not run, adopt stops with that instead of reporting an empty list (#79).
- `homefield uninstall`, `install` and `upgrade` no longer read a failed
  `limactl shell` as "the runner is not registered". `uninstall` used to
  delete the VM and leave the registration on GitHub; `install` with
  `--replace` could remove this VM's own registration. They now stop with
  "could not ask VM ..." and change nothing, and `status` prints
  "runner: unknown" and exits 1 (#80).
- `homefield upgrade` and `uninstall` no longer read a failed `limactl shell`
  as "no job is running" or "the runner has no service", which let them stop
  the runner under a live job (and, with `upgrade`, run provisioning, which can
  restart Docker). They stop with "could not ask VM ..." before anything is
  stopped, `--force` included: it overrides a job that is running, not a VM
  that cannot be reached. `status` prints "job: unknown" instead of "job:
  idle", after the rest of its report, and exits 1 (#82).
- The isolation check and the VM lookup no longer read a failed call as a safe
  answer. A `mount` that fails in the VM was counted as "no host mounts"; a
  failed `/Users` check was read as "cannot see it", and a failed `limactl
  list` as "no VM", so `install` could create a runner group and then fail to
  create a VM that exists. They stop with "could not run ..." or "could not
  ask Lima ...", and `status` prints "VM ...: unknown" and exits 1 (#85).
- `homefield adopt` warns when the runner group allows public repositories, as
  `install` already does, and says so in its summary line ("runner group added,
  but the group allows public repositories"). It read that setting and never
  used it, so a group wider than the docs describe passed silently (#84).

## v0.2.1 (2026-10-18)

Replaces v0.2.0, which is too strict and should not be pinned: its routing
guard failed compliant workflows because of their scripts (below). Nothing in
v0.2.0 is unsafe. Everything else in v0.2.0 is unchanged, so its upgrade notes
apply: run the README's one-liner again, then `homefield upgrade` on each
runner, and bump `routing-guard@v0.1.1` pins to `@v0.2.1`; `homefield adopt`
counts only its own release.

### Fixed

- The routing guard no longer fails a compliant workflow because of a script.
  v0.2.0 matched its unreadable-syntax checks on every line under `jobs:`, so a
  `run: |` script with a line starting with `?`, a bracket or an open quote
  (a multi-line quoted string, a here-document line) failed the guard; real
  workflows hit this in a dozen places. Lines under a block scalar (`|` or `>`)
  are text and are skipped, including one with an anchor or tag
  (`run: &script |`). A key written after the script is still checked.

## v0.2.0 (2026-10-18)

Not a drop-in for v0.1.x, by the rule above: the routing guard now fails on
workflow syntax it cannot read, and `homefield adopt` stops accepting a guard
with `continue-on-error: true`. A workflow written in the plain style (a
`job-id:` line, then `runs-on: ...` on a line of its own) is unaffected; the
expression and its guarantees are unchanged. To upgrade, run the README's
one-liner again, then `homefield upgrade` on each runner. Bump
`routing-guard@v0.1.1` pins to `@v0.2.0`: `homefield adopt` counts only its own
release. Two fixes below close ways to get a job onto the runner past the
guard; both affected v0.1.0 and v0.1.1.

### Fixed

- `homefield adopt` no longer accepts a routing guard that cannot fail the
  check. A guard step, or its job, with `continue-on-error: true` (or
  `${{ true }}`) passed adoption and then stayed green on a routing violation.
  It is now not a guard, as with `if: false`, and so is a reusable workflow
  whose callers all have it; a `continue-on-error` expression is a warning.
  Quoted keys (`"continue-on-error": true`) count the same.
  This affected v0.1.0 and v0.1.1.
- The routing guard fails on workflow syntax it cannot read, instead of passing
  it. It scans workflow files line by line, so a job whose `runs-on` was
  written another way (a quoted `"runs-on"` key, a job as a `{...}` mapping, a
  `<<` merge key, `? runs-on`, or a `jobs :` key with a space) was not seen,
  and an unguarded self-hosted job could sit beside two compliant ones with the
  guard green. It now fails and says to write the job plainly. This affected
  v0.1.0 and v0.1.1. `homefield adopt` shows the same reason.
- `homefield report` now counts a GitHub-hosted job that never got a runner
  (#64). A hosted job still queued, or cancelled before a runner was assigned,
  has no runner name and was dropped as if it had been skipped, so it never
  reached the "queued or running now" and "cancelled before starting" counts.
  It now does, when it asks for one of GitHub's standard images
  (`ubuntu-*`, `macos-*`, `windows-*`). A job that was actually skipped, that
  failed without a runner, or that targets a runner group or custom labels
  is still not counted.
- `homefield adopt` no longer rejects a guard in a reusable workflow because
  one of its callers is disabled (#62). A caller with `if: false` beside one
  that runs made adopt report that the guard never runs. It now blocks only
  when every caller is disabled.
- `homefield status` no longer stops after the VM line when the runner's
  settings can't be read (#63). Reading the name and URL from the runner's
  config failed on missing lines, and that ended the command before the
  "registered, but its details could not be read" line it is meant to print
  and before the service, job and version lines, which is when they are most
  useful.
- `homefield uninstall` no longer leaves a registered runner with no service
  when GitHub refuses the removal (#60). It uninstalls the service before it
  removes the registration, because `config.sh remove` refuses while the
  service exists; if the removal then failed, the runner was still registered
  but the unit it tried to start was gone. It now installs the service again
  and starts it, so the runner keeps taking jobs and `uninstall` can be run
  again.
- `provision.sh`, run by hand on a runner that is running, no longer leaves
  it stopped when it fails (#61). It stops the service to replace the runner
  binary, and only the replacement itself was covered: a failure after that,
  in the workspace hook, the sudo rule or `.env`, exited with the runner down
  and no job able to start. It now starts the service again on any failure
  until it starts it for good at the end. `bin/homefield upgrade` already did
  this from the Mac and is unchanged.

## v0.1.1 (2026-10-18)

Compatible with v0.1.0: the routing expression and `routing-guard`'s rules
are unchanged. To upgrade, run the README's one-liner again, then
`homefield upgrade` on each runner, which installs the workspace fix (#54).
Bump `routing-guard@v0.1.0` pins to `@v0.1.1`: `homefield adopt` counts only
its own release.

### Fixed

- A `container:` job no longer breaks the next job's checkout (#54). The job
  container runs as root, so it left root-owned files in the workspace, and
  the next job, as `runner`, failed to delete them with `EACCES`. Before every
  job, a job-started hook now gives `_work` back to `runner`, through a sudo
  rule for that one script. `bin/homefield upgrade` installs it and fixes
  the files left so far. Running `provision.sh` by hand on a running runner
  restarts it once, to load the hook, which cancels a job in progress.

- Installing on a second Mac with default settings no longer takes over the
  first Mac's runner (#52). Every Mac's default runner name was the guest
  hostname, `lima-homefield`, and registration replaced any runner of that
  name, so the first runner silently stopped working. `homefield install` now
  names the runner after the Mac and the instance (`<local
  hostname>-<instance>`), and before creating anything it refuses a name
  already registered in the scope: `--name` picks another, and the new
  `--replace` removes a stale registration right before registering.
  `provision.sh` no longer registers with `config.sh --replace`, so
  registration itself refuses a taken name when the runners list can't be
  read. `config.sh --replace` also kept the old registration's runner group
  and ignored the one asked for
  ([actions/runner#4091](https://github.com/actions/runner/issues/4091)),
  which could leave a runner in `Default`. Registered runners keep their
  names; nothing to do on upgrade.

### Changed

- The runbook has a *More runners* section: for more than one job at a time,
  add a runner as another VM on the same Mac (`--instance`) or on another
  Mac, with the same label and group. It covers the memory each VM holds,
  putting hooks in before the new runner registers, passing `--name` on
  another Mac with v0.1.0, and what changes once there are several.
- The README installs with `curl` now that the repository is public, and
  `homefield version` prints the same `curl` one-liner when an update is
  available, in place of the `gh api` one.
- `homefield version` checks for updates without `gh` too: it reads the
  public GitHub API with `curl`. `gh`, when installed, is still used first,
  since it can read a private fork.

## v0.1.0 (2026-10-16)

First public release.

- **An isolated runner VM.** Ubuntu 24.04 arm64 in [Lima](https://lima-vm.io)
  with no host mounts, no SSH-agent forwarding and no forwarding of guest
  ports to the Mac. Setup verifies the isolation before it continues. The
  runner is checksum-pinned, with timers for workspace cleanup and idle-time
  OS updates, extra apt packages (`--packages`) and hooks in
  `/etc/homefield/provision.d/`.
- **One-command setup.** `install.sh` installs the tool and Lima, then
  `homefield install`, `upgrade`, `status` and `uninstall` manage the VM and
  the runner registration.
- **Runner group.** For an organization, `homefield install` creates the
  `homefield-ci` runner group (selected repositories only, no public ones),
  or uses an existing one with `--group-exists` when `gh` cannot list groups.
- **Adopting repositories.** `homefield adopt --repo <owner>/<repo>` checks a
  repository's routing and guard, and only then adds it to the runner group
  and switches it to the local runner. It refuses a public repository.
  `homefield route hosted|local` switches repositories back and forth, and
  re-runs runs that were stuck waiting for the local runner.
- **Routing options.** `--events`, `--dependabot` and `--fallback` on
  `homefield adopt`, with the same names on `routing-guard`: which events are
  routed (default `pull_request`), whether Dependabot is routed (default
  `hosted`) and the hosted image jobs fall back to (default `ubuntu-latest`).
  `--label` sets the routing label (default `homefield-ci`).
- **`routing-guard` action.** Fails CI unless every job that can reach the
  runner uses the one reviewed `runs-on` expression, with its guards, and the
  set of routed jobs is the reviewed list. `homefield adopt` counts a guard
  pinned to its own release or a full commit SHA, since it checks the
  workflow with its own copy of the guard's rules.
- **`homefield version`.** Shows the installed ref and commit, and checks
  through `gh` whether the ref has moved or a later release exists.
- **`homefield memory` and `homefield report`.** Per-day memory use and
  out-of-memory kills from the guest's per-minute log, and queue wait,
  duration and minutes of local against hosted jobs from the GitHub API.
