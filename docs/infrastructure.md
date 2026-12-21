# Infrastructure

A v1 fleet is small: two fusebox-backed compute hosts plus one voter host, connected by a WireGuard mesh. Hostnames follow the `serverN` convention — the integer index `N` is what `OpsCenter.Topology` derives every address from (WireGuard `10.80.N.1`, fc-bridge `172.20.N.1`, Fusebox node `fusebox@10.80.N.1`), so a host named anything else resolves no platform addresses. All applications run inside Firecracker micro-VMs on per-host bridge networks; host services (database, reverse proxy, logging, Fusebox) run on bare metal. The shipped `infrastructure/inventories/production/` keeps the reference install's shape with TEST-NET-scrubbed values — your mgmt fork carries your real hostnames, IPs and secrets.

## Servers

Every host we own is a `servers` row, and its **`host_type`** (B-3043) says how
anything can act on it:

| `host_type` | Meaning | Hosts |
|---|---|---|
| `server` | Dedicated bare metal on the WireGuard mesh running **fusebox**. Every maintenance rung (package apply, unit restart, reboot, nftables precheck) executes through its fusebox. `wireguard_ip` is required. | server1, server2 (`compute`), optional extra `build_hosts` |
| `vm` | Cloud VM (or small host) with **no fusebox executor**. Reports through the host-facts reporter (B-822), is planned and scanned like any host, and is never RPC'd: its maintenance is human (or a future SSH path, B-3047). May be off-mesh (`wireguard_ip` nil). | server3 (`db_voters`: consensus voter, no Firecracker); optional off-mesh project nodes |

Example v1 fleet (TEST-NET addresses; yours live in your fork's inventory):

| Server | Type | Public IP | WireGuard IP |
|--------|------|-----------|--------------|
| server1 | server | 203.0.113.11 | 10.80.1.1 |
| server2 | server | 203.0.113.12 | 10.80.2.1 |
| server3 | vm | 203.0.113.13 | 10.80.3.1 |

Code asks `Server.fusebox_backed?/1` (or `Server.fusebox_backed_names/0`), never
`"fusebox" in metadata.capabilities`. The seed (`Release.seed_server_classes`)
declares the type for mesh hosts; a `vm` declares its own when it self-registers
(reporter var `host_facts_reporter_host_type`, default `vm`). Optional extra
hosts (build-only boxes, off-mesh project nodes) join by adding `servers`
rows + inventory entries — no code change (`OpsCenter.Topology` derives
their addresses from the `serverN` index).

### Declaring the fleet (`FLEET_SEED_JSON`)

A server's `class` and `capabilities` are declared intent, not facts a host
reports, so the installation declares them. Set `FLEET_SEED_JSON` on the
`ops_center` project (plaintext config: `set_config_key`, or the project's
config page). Each deploy's `Release.migrate` then runs
`seed_server_classes/0` (merge-only, never creates rows) next to
`seed_managed_services/0`. Without a declaration nothing is seeded, and rows
registered by hand keep `metadata: {}`. That leaves capability checks
answering "no" and `Patroni` polling only self-registered voters, so
`cluster_status` reports no majority on a healthy cluster.

```json
{
  "servers": [
    {"name": "server1", "host_type": "server", "class": "compute",
     "capabilities": ["firecracker", "fusebox", "haproxy_serve", "meili_serve", "postgres"]},
    {"name": "server2", "host_type": "server", "class": "compute",
     "capabilities": ["firecracker", "fusebox", "haproxy_serve", "meili_serve", "postgres"]},
    {"name": "server3", "host_type": "vm", "class": "db_voters",
     "capabilities": ["postgres_voter"]}
  ],
  "backup_hosts": []
}
```

`host_classes` is derived from `servers[].class` unless given. The role lists
(`backup_hosts`, `zfs_replicate_hosts`, `meili_disabled_hosts`,
`build_server_hosts`) are optional. An unknown key or a `host_type` other than
`server`/`vm` fails the boot with the reason, so a typo cannot silently drop a
role. The schema lives in `OpsCenter.FleetSeed`.

## Host Services

| Service | Port | Listens On | Purpose |
|---------|------|-----------|---------|
| HAProxy | 80, 443 | 0.0.0.0 | Reverse proxy, TLS termination (Let's Encrypt) |
| HAProxy (Meilisearch) | 7700 | 172.20.{1,2}.1 | Meilisearch search proxy (backend at :7701) |
| PostgreSQL | 5432 | 127.0.0.1 | Primary database (via Patroni HA) |
| PgBouncer | 6432 | 127.0.0.1 + 172.20.{1,2}.1 | Connection pooling |
| Patroni Raft | 5010 | {wg_ip} | PostgreSQL HA consensus (built-in Raft DCS) |
| VictoriaLogs insert frontend | 9428 | fc-bridge gateway | Log ingest only, select disabled (B-3079) |
| VictoriaLogs store | 9429 | fc-bridge gateway | Log store + select, basic auth; only ops_center reads (B-3079) |
| Meilisearch | 7701 | 0.0.0.0 | Full-text search engine (Podman container) |
| Fusebox | BEAM | 0.0.0.0 | BEAM-native host daemon (VM management via Erlang RPC) |
| WireGuard | 51820 | 0.0.0.0 | Server-to-server VPN |
| EPMD | 4369 | 0.0.0.0 | Erlang Port Mapper Daemon |

## Networking

### Default address plan

OpsCenter (`OpsCenter.Topology`) and the host agent (`Fusebox.Config.bridge_network/0`)
share one default plan. Host N (the integer in `serverN`) gets:

| Purpose | Address | Override |
|---|---|---|
| WireGuard mesh / Fusebox node | `10.80.N.1` (`fusebox@10.80.N.1`) | `:topology, wireguard_prefix` |
| fc-bridge subnet | `172.20.N.0/24` | `:topology, bridge_prefix/bridge_octet_offset`; host `FUSEBOX_BRIDGE_PREFIX` / `FUSEBOX_BRIDGE_HOST_OFFSET` |
| Bridge gateway (PgBouncer, syslog) | `172.20.N.1` | — |
| Build-agent host VM | `172.20.N.11` | `:topology, build_agent_host_octet` |
| Control-plane host VM | `172.20.N.12` | `:topology, ops_center_host_octet` |
| Project VXLAN overlay | `10.10.<network_id>.0/24` | — |

`FLEET_SERVERS` (comma-separated names) lists the hosts OpsCenter dials; it is
empty by default. Any per-host address can be pinned with
`FUSEBOX_MGMT_IP_<NAME>`, `FC_HOST_<NAME>` or `FC_WG_IP_<NAME>`. If you change
the plan, change it on both sides and in the nftables rules together.

A host's mesh/management address comes from its `servers.wireguard_ip` row
when one is known, which also lets a host whose name does not follow `serverN`
be dialled. OpsCenter refreshes these every few minutes and, with
`TOPOLOGY_CACHE_FILE` set (a path on persistent storage), writes them to that
file so the next boot uses them before the database is reachable. Precedence:
per-host env pin > servers table > derived plan.

### WireGuard Mesh (10.80.0.0/16)

Server-to-server encrypted tunnel. Carries:
- Patroni Raft consensus (port 5010)
- PostgreSQL replication
- VXLAN overlay traffic
- Cross-server HAProxy routing (DNAT rules forward WireGuard IP:4000 to OpsCenter VM)

### Firecracker Bridge (172.20.{1,2}.0/24)

Each server has its own `fc-bridge` subnet (server1: `172.20.1.0/24`, server2: `172.20.2.0/24`):

| Server | Bridge IP | Gateway | VMs |
|--------|-----------|---------|-----|
| server1 | 172.20.1.1 | fc-bridge | 172.20.1.11+ |
| server2 | 172.20.2.1 | fc-bridge | 172.20.2.11+ |

Typical allocation:
- Host gateway: {server}.1
- Build VM: {server}.11
- OpsCenter: {server}.12
- Tenant VMs: dynamic (assigned by fusebox from recovery.json or next-free-IP)


VMs access host services (PgBouncer, VictoriaLogs) via the bridge gateway IP.

### VXLAN Overlays (10.10.x.0/24)

Per-project overlay networks for Erlang clustering, tunneled over WireGuard:

| Project | Network ID | Subnet | Bridge |
|---------|-----------|--------|--------|
| ops_center | 1 | 10.10.1.0/24 | vxbr-ops_center |
| blog_app | 2 | 10.10.2.0/24 | vxbr-blog_app |
| third_app | 3 | 10.10.3.0/24 | vxbr-third_app |

Each VM gets an eth1 interface on its VXLAN bridge. Server1 VMs use .1, Server2 VMs use .2, host uses .254.

VXLAN settings: UDP port 4789, MTU 1370, distribution ports 9100-9155.

### Firewall (nftables)

Managed by Ansible. Two rulesets, both applied by a full `site.yml` run:

- `nftables.conf.j2`, the server ruleset, on `firecracker_hosts` (compute and build hosts);
- `nftables-sentinel.conf.j2`, a minimal ruleset (SSH, WireGuard, mesh-only PostgreSQL/Patroni), on `db_voters`. `sentinel.yml` applies the same ruleset.

Public SSH on both follows the inventory's `external_access` policy (port, allowed sources, optional knock). Key rules of the server ruleset:

- Bridge isolation: fc-bridge VMs can only reach host services on specific ports
- Egress filtering: VMs cannot initiate arbitrary outbound connections (managed via Fusebox nftables rules)
- VXLAN injection protection: External VXLAN packets are dropped
- DNAT: WireGuard IP → OpsCenter VM for cross-server routing
- Meilisearch access: `172.20.{1,2}.0/24`, `10.80.0.0/16`, and `127.0.0.1` can reach ports 7700 (HAProxy frontend) and 7701 (Meilisearch direct) — needed so VMs can search through HAProxy

> **Note:** VMs on `fc-bridge` must be allowed to reach port 7700 (the HAProxy frontend for Meilisearch); deploy nftables changes via Ansible, never by hand.

#### Flow matrix and invariant check

`infrastructure/firewall/flow_matrix.json` declares, per source zone
(internet, mesh host, other mesh address, local guest, control-plane-marked
guest, remote guest), which host ports must be reachable; everything else in
the checked universe must be dropped. `mix opscenter.firewall_check`
evaluates a ruleset exhaustively against it:

- `--render` renders the template for the example inventory (locally, no
  host contacted) and checks the result. The quality gate runs this
  (`firewall_check` step), so a change that opens an undeclared flow, closes
  a declared one or leaves the input policy anything but drop fails.
- `--ruleset FILE` checks a rendered file or a live `nft -j list ruleset`
  dump (`.json`) — run it against each host's loaded ruleset to catch drift
  and hand edits.

An expression the evaluator does not understand makes the affected cells
fail as undecidable rather than being guessed. Change the matrix and the
template in the same commit, and review the matrix like code: it is the
contract, not documentation.

## Projects

| Project | Slug | Repo | Release Name | Domain | VM IP | Memory | CPU | Network ID |
|---------|------|------|-------------|--------|-------|--------|-----|------------|
| OpsCenter | ops_center | ops_center | ops_center | ops-center.example.com | 172.20.0.12 | 1024 MB | 2 | 1 |
| Blog | blog_app | blog-site | blog | blog.example.org | 172.20.0.20 | 512 MB | 1 | 2 |
| Strategic Change Engine | third_app | third_app | third_app | third.example.org | 172.20.0.21 | 1024 MB | 1 | 3 |

Note: blog_app's repo is "blog-site" and its release name is "blog" (not "blog_app").

## Database

### PostgreSQL HA

- **Patroni** manages PostgreSQL replication and automatic failover
- **Patroni Raft** (built-in) is the distributed consensus store for leader election (port 5010 via WireGuard, data in `/var/lib/patroni/raft/`)
- Server1 is typically the primary; Server2 is the synchronous replica
- Connection pooling via **PgBouncer** (port 6432)
- Database password contains `/` characters — URL-encoded as `%2F` in DATABASE_URL

### Databases

- `ops_center` — OpsCenter data
- `blog` — blog.example.org blog
- `third_app` — Strategic Change Engine

### Backups

- **pg_dump** daily at 02:00 UTC via systemd timer
- Local retention: 7 days in `/var/backups/postgres/`
- Remote: Tarsnap encrypted archives (7 daily, 4 weekly, 12 monthly)
- Managed by `db_backup` Ansible role

## Firecracker VM Management

### fusebox-ctl

Shell script at `/usr/local/bin/fusebox-ctl` managing VM lifecycle:

```bash
fusebox-ctl start <name> --image <path> --memory <mb> --cpu <n> --ip <ip> \
  [--persistent] [--cluster-bridge <bridge>] [--cluster-ip <ip>]
fusebox-ctl stop <name> [--force]
fusebox-ctl list
fusebox-ctl status <name>
fusebox-ctl logs <name>
fusebox-ctl ssh <name> [command]
fusebox-ctl push-env <name> <env-file>
fusebox-ctl image-inject <base> <tarball> <output> [--size <gb>]
fusebox-ctl cleanup [--keep <n>]
```

### Host Daemon (fc-hostd)

Python HTTP API wrapping fusebox-ctl for VM-to-host communication:
- Bound to 172.20.0.1:9090 (bridge network only)
- Bearer token authentication
- 13 endpoints: VM start/stop/status/list, image-inject, push-env, exec, logs, cleanup
- Systemd service: `fc-hostd.service`
- Config: `/etc/fc-hostd/env`

See `docs/host-daemon-api.md` for full API specification.

## Meilisearch

Meilisearch v1.12 provides full-text search for example_app trademarks data. Runs as a Podman container (quadlet) on both servers.

### Container Config

Source: `/etc/containers/systemd/meilisearch.container`
```
Image:       getmeili/meilisearch:v1.12
Network:     host (binds 0.0.0.0:7701)
Volume:      /var/lib/meilisearch/data:/meili_data
Environment: /etc/meilisearch.env
```

### Environment (`/etc/meilisearch.env`)

```
MEILI_ENV=production
MEILI_MASTER_KEY=<redacted — same on both servers>
MEILI_DB_PATH=/meili_data
MEILI_NO_ANALYTICS=true
MEILI_MAX_INDEXING_MEMORY=1GiB
MEILI_HTTP_PAYLOAD_SIZE_LIMIT=200MB
MEILI_LOG_LEVEL=info
MEILI_HTTP_ADDR=0.0.0.0:7701
```

### Architecture (B-094 per-node index — since 2026-06-07)

```
  S3 parquet (source of truth, append-only)
       │                          │
       │ per-node tail            │ per-node tail
       ▼                          ▼
  server1 Meilisearch        server2 Meilisearch
  172.20.1.1:7701         172.20.2.1:7701
       ▲                          ▲
       └────── active/active ─────┘
  HAProxy frontend {fc_bridge_ip}:7700 on each host
       ▲
  VMs (example_app)
```

- **Each node builds its own index** from S3 parquet (example_app
  `LocalIndexReconciler` + api tail). There is **no host-to-host rsync** —
  removed in the B-094 Phase 2 cutover.
- **HAProxy frontend** at `{fc_bridge_ip}:7700`; backend is active/active
  (`meili-local` + `meili-peer`, both `check`, no `backup`). `meili-peer`
  targets the **peer's fc_bridge_ip** (routed over wg0) — never the WireGuard
  IP, which Meilisearch does not bind (B-043).
- **Meilisearch container** binds `{fc_bridge_ip}:7701` (B-043)
- **nftables** allows `fc-bridge` subnet and WireGuard IPs to both ports 7700 and 7701
- HAProxy health check uses `expect status 200` (Meilisearch v1.12 returns 200, not 204)
- **Backup**: daily content-addressed snapshot (`IndexArtifact`), cut by
  example_app post-compaction, fusebox-distributed to the peer. Per-node index
  state + the latest snapshot are visible on `/drift` (SEARCH INDEX row).
- Operational procedures: `infrastructure/runbooks/meilisearch.md`

### Index: `trademarks`

| Property | Value |
|----------|-------|
| Primary key | `id` |
| Searchable attrs | `text_raw`, `text_norm` |
| Filterable attrs | `jurisdiction`, `source`, `status`, `mark_type`, `nice_classes`, `vienna_classes`, `is_negative`, `application_date` |
| Sortable attrs | `fetched_at` |

`primaryKey` must be explicitly set to `id` when creating the index — Meilisearch infers primary key from fields ending in `id`, and having both `id` and `mark_id` in documents causes a `index_primary_key_multiple_candidates_found` error.

### Data Volume & Memory Projection

Current state (2026-05-29):

| Metric | Server1 | Server2 |
|--------|---------|---------|
| Documents indexed | ~1.0M (indexing) | ~1.3M (indexing) |
| Process RSS | ~2.0 GB | ~2.0 GB (est.) |
| Data on disk | 1.7 GB | 1.7 GB (est.) |

Only French (FR) marks are currently ingested: 671 partitions, ~3.25M total rows spanning 1961–2028.

**Per-document overhead**: ~2 KB RAM, ~500 bytes disk

**Projected for full FR (3.25M marks):**
| Resource | Estimate |
|----------|----------|
| RAM (RSS) | ~6-7 GB |
| Disk | ~5-6 GB |
| Indexing memory (peak) | Same (MEILI_MAX_INDEXING_MEMORY caps at 1 GiB) |

**Scaling for multiple jurisdictions:** multiply by number of jurisdictions. Server has 62 GiB RAM — headroom for many jurisdictions on both servers.

**Key constraint:** `MEILI_MAX_INDEXING_MEMORY=1GiB` limits the indexing thread to 1 GiB, but the mmapped database + query cache grows with the index size. If memory becomes tight, increase `MEILI_MAX_INDEXING_MEMORY` or add `MEILI_INDEXING_THREADS`.

### Health

```
curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.1.1:7700/health
# → {"status":"available"}

curl -s -H "Authorization: Bearer $MEILI_MASTER_KEY" http://172.20.1.1:7700/indexes/trademarks/stats
# → {"numberOfDocuments":901370,"isIndexing":true,...}
```

### Ingest Pipeline (example_app)

1. **`IngestReconciliationWorker`** — Lists S3 keys under `data/jurisdiction=fr/`, diffs against `ingest_partitions` table, enqueues `MeilisearchReindexWorker` jobs for new/missing partitions
2. **`MeilisearchReindexWorker`** — Downloads parquet from S3, reads via Explorer, batches rows into Meilisearch via `POST /indexes/trademarks/documents`

Retriggering a full reindex (after index wipe or code change):
```sql
UPDATE ingest_partitions SET status = 'pending' WHERE status = 'indexed';
-- then enqueue IngestReconciliationWorker via Oban
```

### Deploy History (2026-05-29)

| Change | What | How |
|--------|------|-----|
| HAProxy health check | `expect status 204` → `200` | Ansible template fix |
| Firewall port 7700 | Added to nftables for fc-bridge | Ansible nftables role |
| Primary key error | `mark_id` removed from indexed docs | example_app commit `90393ee7` |
| Index recreation | Deleted + recreated with `primaryKey: "id"` | Manual curl on server1 |
| Oban queue stuck | Paused/resumed ingestion queue | Manual fusebox-ctl RPC |

### Key Playbooks

| Playbook | Purpose |
|----------|---------|
| `site.yml` | Full infrastructure setup from scratch |
| `bootstrap-vms.yml` | Complete VM-based deployment (core + VMs + OpsCenter) |
| `deploy-vm.yml` | Generic project VM deployment |
| `deploy-project.yml` | Deploy single project (wraps project role) |
| `deploy-all.yml` | Deploy all projects |
| `create-databases.yml` | Create PostgreSQL databases and users |
| `deploy-backups.yml` | Deploy backup system |
| `setup-cluster-networks.yml` | Create VXLAN overlay networks |
| `provision-project.yml` | Provision new project infrastructure |
| `cleanup-host.yml` | Remove old bare-metal artifacts |
| `verify-infrastructure.yml` | Health check all infrastructure |

### Key Roles

| Role | Purpose |
|------|---------|
| `common` | Base system setup, packages, SSH |
| `wireguard` | Server-to-server VPN |
| `haproxy` | Reverse proxy with Let's Encrypt |
| `postgresql` | Database installation and config |
| `patroni` | PostgreSQL HA failover |
| `pgbouncer` | Connection pooling |
| `victorialogs` | Log aggregation |
| `firecracker` | VM runtime, fusebox-ctl, networking |
| `firecracker_image` | Build VM base images |
| `build_container` | Build VM with Elixir/Node toolchain, plus `bubblewrap` and `setpriv` for the build agent sandbox |
| `fusebox` | BEAM-native host daemon |
| `project` | Generic project deployment |
| `project_network` | VXLAN overlay network setup |
| `db_backup` | Database backup system |

### Inventory

```
infrastructure/
├── inventories/production/
│   └── hosts.yml              # Server definitions
├── group_vars/
│   ├── all.yml                # Global config (projects, networks, versions)
│   ├── postgres.yml           # Database config
│   └── vault.yml              # Encrypted secrets (ansible-vault)
├── playbooks/                 # 26 playbooks
├── roles/                     # 17 roles
└── runbooks/                  # 6 operational runbooks
```

## Secrets Management

### Vault Secrets (Ansible)

Encrypted with `ansible-vault` in `<inventory>/group_vars/vault.yml`:
- PostgreSQL user passwords
- SECRET_KEY_BASE, TOKEN_SIGNING_SECRET, CLOAK_KEY
- Mail provider key, optional: `vault_brevo_api_key` (Brevo) or `vault_postmark_server_token` (Postmark). Without one, mail is off. See `OpsCenter.Mailer.Provider`.
- GitHub webhook secret
- Tarsnap key
- Internal API token, Host Daemon token
- Deploy SSH key

### Application Secrets

Stored in OpsCenter's database, encrypted with Cloak (AES-256-GCM):
- Organized by `service` and `key` (e.g., service="bunny", key="storage_api_key")
- Mapped to project env vars via ContainerBindings
- Decrypted at env file generation time, never exposed in UI

## Monitoring & Alerting

### Data Collection

Every minute, Oban workers collect:
- **Metrics**: CPU, memory, disk from Prometheus or :os_mon fallback
- **Health checks**: HTTP health check probes against all services
- **Server state**: Fusebox node list
- **VM state**: Fusebox VM state
- **Database stats**: PostgreSQL replication lag, sizes, connections

### Alert Thresholds

| Check | Threshold | Cooldown |
|-------|-----------|----------|
| Service health | 3 consecutive failures | 30 minutes |
| CPU usage | > 90% | 30 minutes |
| Memory usage | > 90% | 30 minutes |
| Disk usage | > 85% | 30 minutes |
| Stuck deployment | > 30 minutes in pending/building/deploying | 30 minutes |

Alerts are sent via email (Postmark) and tracked with AlertNotification records.

## Access

| Resource | URL/Address |
|----------|------------|
| OpsCenter | https://ops-center.example.com |
| Server1 SSH | `ssh root@203.0.113.11` |
| Server2 SSH | `ssh root@203.0.113.12` |
| PgBouncer | 127.0.0.1:6432 (from host) or 172.20.0.1:6432 (from VM) |
