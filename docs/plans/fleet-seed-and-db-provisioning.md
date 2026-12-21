# Plan: installation fleet declaration (B-2) and provisioning without root SSH (B-1)

Two backlog tickets from the same fleet check, fixed together because B-1's
fix depends on B-2.

## B-2: hand-registered servers never get a class or capabilities

### Observation

`cluster_status` reports `NO majority verdict` on a healthy three-member
Patroni cluster. `Patroni.endpoints/0` only polls servers whose
`metadata.capabilities` contain `postgres` or `postgres_voter`. Servers
registered by hand (`Bootstrap.register_server`) have `metadata: {}`, and the
only mechanism that fills them, `Release.seed_server_classes/0`, reads
`config :ops_center, :fleet_seed`, which no release configuration sets (only
`test/support/fleet_seed_fixture.ex`). The host-scoped `ManagedService`
declarations resolve hosts through the same empty seed and are skipped.

### Change

1. **`OpsCenter.FleetSeed`** (new, pure): decodes and validates a fleet
   declaration from JSON into the exact shape the seeds already read
   (`FleetSeedFixture.config/0`): `servers`, `host_classes`,
   `decommissioned_servers` and the role lists (`backup_hosts`,
   `zfs_replicate_hosts`, `meili_disabled_hosts`, `build_server_hosts`).
   - `host_type` is whitelisted (`server`, `vm`); no `String.to_atom/1` on input.
   - Unknown top-level keys are an error (a typo must not silently drop a role).
   - `host_classes` is derived from `servers[].class` when not given.
2. **`config/runtime.exs`**: `FLEET_SEED_JSON`, when set, becomes
   `config :ops_center, :fleet_seed`. Unset keeps today's behaviour. It is
   plaintext project config (Tier 3), so an installation sets it with
   `set_config_key` and the reconciler applies it; no host file, no Ansible
   writer.
3. **`Release.migrate/0`** also runs `seed_server_classes/0` (idempotent,
   merge-only, never creates rows), next to `seed_managed_services/0`, so a
   declared fleet reaches existing rows on the next deploy without a manual
   `eval`.
4. **Visibility**: without a majority, `Patroni.resolve/2` says why. It names
   the members that appear in the views but are not configured voters
   ("never polled: no postgres capability in their server record"), instead of
   a bare `NO majority verdict`.
5. **Docs**: `docs/infrastructure.md` gains "Declaring the fleet" with an
   example `FLEET_SEED_JSON`.

### Tests (first)

- `test/ops_center/fleet_seed_test.exs`: the fixture's fleet round-trips
  from JSON; `host_type` whitelist; unknown keys rejected; derived
  `host_classes`; `nil`/empty input means no seed.
- `test/ops_center/infrastructure/patroni_test.exs`: a lone view plus members
  without the capability yields a note naming the unpolled members.

## B-1: provisioning cannot reach the database host

### Observation

`provision_project` stopped after generating a project's secrets: no role,
no database. `SshProvisioner.provision/4` runs every host step over root SSH
from the control-plane VM. Hardened hosts refuse that at three layers (no
tcp/22 from the VM bridge, `PermitRootLogin no`, no key). The step log is
only broadcast, so the failure could not be read afterwards.

### Design

- **No root SSH.** Host steps move to the host agent (Fusebox, ops-center-host)
  over the existing Erlang distribution RPC.
- **Privileged steps go through `fusebox-priv`**, the validated root-owned
  helper (security playbook, B-1461 direction): fixed verbs, identifiers
  checked against `[a-z_][a-z0-9_]{0,62}`, extensions against an allowlist,
  passwords on stdin and never in argv, logs or errors.
- **Target the Patroni leader's host**, resolved with the majority verdict
  (needs B-2). No verdict means refuse with a clear reason, never guess.
- **Refuse before generating anything** when the target cannot be reached
  (no leader verdict, no host agent on the leader).
- **Persist the step log and failure reason** on the project, readable via
  `get_project_by_slug`.

Exact module and verb names follow the code map and are filled in below
before implementation.

### Tests (first)

ops-center-host: verb argument validation and stdin handling in
`fusebox-priv`; the RPC functions with the command seam stubbed.
ops-center: target resolution (leader verdict, refusal paths), the provisioner
calling the host agent instead of SSH, persisted failure reason.

## Not in scope

- Re-opening root SSH from VMs (would undo host hardening).
- Running the new code on a live fleet: the tests are written but not run in
  this change (no Elixir toolchain on the author's machine, no CI upstream).
  A maintainer runs `scripts/quality.sh prepush` before merging.
