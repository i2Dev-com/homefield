# Security

This project runs pull-request code on your machine, so its isolation is the
point. Please report weaknesses in it privately.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting: the **Security** tab of this
repository → *Report a vulnerability*. Please don't open a public issue for
anything in scope below: escaping the VM, reading the host's files or
credentials, or bypassing the routing guard. The known limitations further
down are documented behaviour, so a public issue is fine for those. Include
what you ran, what you expected and what happened; a reproduction from
inside the guest is ideal.

We aim to acknowledge reports within a week and to credit reporters unless
they'd rather not be.

## Audit and researcher invitation

HomeField's four security invariants (reviewed `runs-on` expressions,
fail-closed line scanner, guest isolation verification, and stdin-only token
handling) are mapped line-by-line to code and test suites in
[the security audit and invariant map](docs/security-audit.md).

Independent security researchers and reviewers are explicitly invited to audit
`routing-guard/`, `vm/lima.yaml`, `vm/provision.sh`, and `bin/`. No separate PGP
key is needed — submit findings through GitHub's private vulnerability reporting
flow above, and let us know whether and how you would like to be credited.

## What is in scope

- Escaping the VM, or reading the host's files or credentials from it.
- Getting the runner to run code from a fork, or from Dependabot or on a push
  when the repository has not opted those in (`dependabot: local`, `push` in
  `events`), despite the canonical routing expression; or a `runs-on` that
  reaches the runner while `routing-guard` passes. The bypasses of the guard
  found so far are documented, with the fix each one shipped in, in
  [the routing guard's contract and past bypasses](docs/security.md).
- Leaking registration or removal tokens (they should only ever reach the VM
  on stdin).
- `bin/homefield` or `provision.sh` doing something unsafe with their inputs.

## Known limitations

These are documented and not treated as vulnerabilities; see the
[trust boundary](docs/runbook.md#trust-boundary):

- **Network:** jobs can reach the internet and the LAN. On VMs created on
  Lima ≥ 2.3.0 (the minimum; `networkOpts.hostLoopback: false` in
  `vm/lima.yaml`, honoured since Lima 2.3.0, lima-vm/lima#5581)
  `host.lima.internal` answers from the gateway itself
  and nothing bound to the host's loopback is reachable through it —
  `*`-bound services included, though they stay reachable through the
  host's LAN address. `install` and `upgrade`
  probe the truth from inside the guest and warn or refuse accordingly
  ([#18](https://github.com/i2Dev-com/homefield/issues/18)).
- **Public repositories are not supported.** A pull request runs its own
  workflow files, so anyone who can open one can change `runs-on`. Only
  private repositories may reach the runner.
- **Inside the VM, jobs are root-equivalent** (the `docker` group), and use
  passwordless `sudo` as on a hosted runner; neither adds reach the other did
  not give. Repositories sharing the runner can see what earlier jobs left
  behind.
- **The Rosetta share** ([#21](https://github.com/i2Dev-com/homefield/issues/21)):
  with Rosetta enabled (`vm/lima.yaml`, `vmOpts.vz.rosetta`), Lima shares
  Apple's x86-64 translator into the guest as
  `vz-rosetta on /mnt/lima-rosetta` — two Apple-owned runtime files, nothing
  of the host's, writes refused (Lima's mount line carries the `rw` flag, but
  a root write fails with EPERM — [#348](https://github.com/i2Dev-com/homefield/issues/348);
  the probe verifies the refusal, not the flag). The isolation probe excludes
  that exact line only while a root write into the share fails (a share that
  accepts a write counts as a host mount, and so does one the probe cannot
  run for) and refuses every other host mount.

## Supported versions

Fixes land on `main` and ship in a new release. Only the latest release is
supported.
