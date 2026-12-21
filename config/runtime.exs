import Config

# Logger macros resolve at eval time in runtime.exs via require.
require Logger

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/ops_center start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :ops_center, OpsCenterWeb.Endpoint, server: true
end

config :ops_center, OpsCenterWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4050"))]

# Mobile API CORS origins (B-158). Comma-separated allow-list, e.g.
# "https://app.ops-center.example.org,opscentermobile://". Falls back to the
# permissive dev default in config.exs when unset — outside prod.
# B-4852: in prod an unset list allows no browser origin (native apps send
# none); the "*" dev default stays for dev/test only.
case System.get_env("MOBILE_CORS_ORIGINS") do
  origins when origins in [nil, ""] ->
    if config_env() == :prod do
      config :cors_plug, origin: []
    else
      :ok
    end

  origins ->
    config :cors_plug, origin: origins |> String.split(",") |> Enum.map(&String.trim/1)
end

# Static OAuth 2.1 clients (B-1266, seeded at boot by
# OpsCenter.Startup.OauthClients — see its moduledoc for why not mix).
# JSON array of {client_name, redirect_uris[], scope?, skip_consent?}; reloading this env
# var and rebooting the node (re)applies registration. An invalid entry is
# logged and skipped, never a boot failure.
case System.get_env("OPSCENTER_OAUTH_STATIC_CLIENTS") do
  raw when raw in [nil, ""] ->
    :ok

  json ->
    case Jason.decode(json) do
      {:ok, entries} when is_list(entries) ->
        clients =
          for entry <- entries, is_map(entry) do
            %{
              client_name: entry["client_name"],
              redirect_uris: entry["redirect_uris"] || [],
              scope: entry["scope"] || "api",
              # B-5092: true for an add-on mounted under ops center's origin.
              skip_consent: entry["skip_consent"] == true
            }
          end

        if clients == [] do
          :ok
        else
          config :ops_center, :oauth_static_clients, clients
        end

      {:ok, _not_a_list} ->
        Logger.error("OPSCENTER_OAUTH_STATIC_CLIENTS must be a JSON array — ignoring")

      {:error, reason} ->
        Logger.error("OPSCENTER_OAUTH_STATIC_CLIENTS is not valid JSON (#{inspect(reason)}) — ignoring")
    end
end

# B-195: enable the meili primary→replica replication cadence at runtime without a
# redeploy (config.exs defaults it off). Set MEILI_REPLICATION_ENABLED=true on the
# ops_center VM (Project.config) at the watched cutover, once the replica datasets
# exist. Deep-merges over the config.exs :meili_replication block (keeps topology).
if System.get_env("MEILI_REPLICATION_ENABLED") == "true" do
  config :ops_center, :meili_replication, enabled: true
end

# B-605 static edge: gates the HAProxyDeriver's per-tick runtime domain-map
# maintenance (sync_domain_maps) + the seed helper. Off until the fleet edge runs
# the static-config + runtime-state model; flip via HAPROXY_STATIC_EDGE on the
# ops_center VM (Project.config, no redeploy) once the hosts are cut over. During a
# single-host canary the map is maintained by hand (seed_domain_maps).
if System.get_env("HAPROXY_STATIC_EDGE") == "true" do
  config :ops_center, :haproxy_static_edge, true
end

# B-279/B-280/B-297: the sharded build→serve transport + rolling restart-import
# activation cadence. config.exs defaults both flags off + `serving_targets` empty.
# Serving targets use `<pool>/meili_recvbase` as the recv base and a SIBLING
# `<pool>/meili` clone served at /var/lib/meilisearch, so `zfs receive` never sees
# the served clone as busy. Each flag can also be toggled via env on the
# ops_center VM — no redeploy, instantly reversible.
# **Enable transport + activation TOGETHER**: the B-297 gate compares the build
# watermark against the SERVING watermark, so transport alone would re-quiesce every
# tick until activation catches serving up. Procedure: infrastructure/runbooks/meili-auto-sync.md.
# Serving targets and the build server are deployment config (see
# OPS_CENTER_EXTRA_CONFIG at the end of this file); the transport/activation
# cadence is enabled there too, together.

# MEILI_BUILD_SERVER is the env escape hatch for the build host.

case System.get_env("MEILI_BUILD_SERVER") do
  nil -> :ok
  "" -> :ok
  server -> config :ops_center, :meili_replication, build_server: server
end

# Emergency override (rarely needed): an explicit env var flips the baked prod
# default. "false" disables, "true" re-enables; anything else leaves the config
# default untouched (so a dropped/absent env var can never silently disable the
# cadence — the B-406 footgun).
case System.get_env("MEILI_TRANSPORT_ENABLED") do
  "true" -> config :ops_center, :meili_replication, transport_enabled: true
  "false" -> config :ops_center, :meili_replication, transport_enabled: false
  _ -> :ok
end

case System.get_env("MEILI_ACTIVATION_ENABLED") do
  "true" -> config :ops_center, :meili_replication, activation_enabled: true
  "false" -> config :ops_center, :meili_replication, activation_enabled: false
  _ -> :ok
end

# B-454: serving-base staleness budget — past this age a busy builder no longer
# defers the ship (default 2h; see MeiliReplication.transport_max_staleness_ms/0).
if staleness_min = System.get_env("MEILI_TRANSPORT_MAX_STALENESS_MIN") do
  config :ops_center, :meili_replication, transport_max_staleness_ms: String.to_integer(staleness_min) * 60_000
end

# B-1959: activation cadence — how far behind a serving host may fall before it
# rolls (default 4h; see MeiliReplication.activation_lag_threshold_ms/0). Escape
# hatch to tighten or relax it without a code change.
if activation_lag_min = System.get_env("MEILI_ACTIVATION_LAG_MIN") do
  config :ops_center, :meili_replication, activation_lag_threshold_ms: String.to_integer(activation_lag_min) * 60_000
end

if config_env() == :prod do
  # OpsCenter.Runtime.Secrets.bootstrap!() is for *tenant* VMs that need to
  # fetch a sealed env bundle from OpsCenter at boot. OpsCenter IS that
  # issuer — it has no upstream to fetch from. Every previous "boot
  # from self" guard (own-IP check 2026-04; unconditional /run/ops/endpoint
  # blank 2026-05-21) was a workaround for an architectural mistake:
  # calling bootstrap from the issuer's own runtime.exs. The 2026-05-21
  # incident (heart respawn-loop after a clean deploy, because the env
  # file carried a now-dead OPS_CENTER_URL that OpsCenter.Runtime trusted over
  # /run/ops/endpoint) is the third reproduction of the same bug class.
  #
  # Right fix: don't bootstrap at all here. OpsCenter reads its secrets
  # straight from /etc/app.env (sourced by the VM init), exactly like
  # the pre-bootstrap path always did. /run/ops/endpoint and
  # OPS_CENTER_URL written to ops_center's env file are now purely
  # informational — they no longer gate the boot.

  # B-3077: CLOAK_KEYS (a keyring, see OpsCenter.Vault.Keyring) wins when set;
  # CLOAK_KEY is then only a fallback value and may be absent.
  cloak_keys = System.get_env("CLOAK_KEYS")

  cloak_key = System.get_env("CLOAK_KEY")

  if cloak_key in [nil, ""] and cloak_keys in [nil, ""] do
    raise """
    environment variables CLOAK_KEY and CLOAK_KEYS are both missing.
    Generate a key with: :crypto.strong_rand_bytes(32) |> Base.encode64()
    """
  end

  database_url =
    System.get_env("DATABASE_URL") ||
      if db_host = System.get_env("DB_HOST") do
        db_port = System.get_env("DB_PORT", "5432")
        db_user = System.get_env("DB_USER", "postgres")
        db_password = System.get_env("DB_PASSWORD", "")
        db_name = System.get_env("DB_NAME", "postgres")
        "ecto://#{db_user}:#{URI.encode_www_form(db_password)}@#{db_host}:#{db_port}/#{db_name}"
      end ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  # Cluster topologies — libcluster handles discovery, connection, and self-healing
  cluster_nodes =
    case System.get_env("CLUSTER_NODES") do
      nil ->
        []

      "" ->
        []

      nodes ->
        nodes
        |> String.split(",", trim: true)
        |> Enum.map(&(&1 |> String.trim() |> String.to_atom()))
    end

  # B-4844: no fallback cookie — a well-known default lets anyone who reaches
  # a distribution port run code on the node.
  fusebox_cookie =
    case System.get_env("FUSEBOX_COOKIE") do
      cookie when cookie in [nil, ""] ->
        raise "Missing environment variable `FUSEBOX_COOKIE` (the Erlang cookie shared with the Fusebox host daemons)."

      cookie ->
        String.to_atom(cookie)
    end

  # The deployment's address plan must be in place before the per-host
  # derivations below; the extra config file itself is imported at the end.
  OpsCenter.Topology.apply_config_file(System.get_env("OPS_CENTER_EXTRA_CONFIG"))
  # B-4868: servers-table addresses cached by Topology.AddressCache on the
  # last run; they win over the name-derived plan on the boot dial path.
  OpsCenter.Topology.apply_address_cache(System.get_env("TOPOLOGY_CACHE_FILE"))

  # B-171: the fleet is FLEET_SERVERS (comma-separated `serverN` names; empty
  # when unset — no fusebox nodes are dialled). Every per-server address is a
  # pure function of the index in `OpsCenter.Topology`; any of them can be
  # pinned per host with `<VAR>_<NAME>` (e.g. FUSEBOX_MGMT_IP_SERVER1,
  # FC_HOST_SERVER1, FC_WG_IP_SERVER1) when a host departs from the plan.
  fleet_servers =
    case System.get_env("FLEET_SERVERS") do
      blank when blank in [nil, ""] -> []
      list -> list |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end

  per_host_env = fn var, name -> System.get_env("#{var}_#{String.upcase(name)}") end

  fusebox_mgmt_ip_for = fn name ->
    per_host_env.("FUSEBOX_MGMT_IP", name) || OpsCenter.Topology.fusebox_mgmt_ip(name)
  end

  # `:hosts` is the address used to *reach* a host from a VM; the plan default
  # is its WireGuard IP.
  fc_host_for = fn name ->
    per_host_env.("FC_HOST", name) || OpsCenter.Topology.wireguard_ip(name)
  end

  fc_wireguard_ip_for = fn name ->
    per_host_env.("FC_WG_IP", name) || OpsCenter.Topology.wireguard_ip(name)
  end

  fusebox_nodes =
    Enum.map(fleet_servers, fn name -> :"fusebox@#{fusebox_mgmt_ip_for.(name)}" end)

  topologies =
    [
      ops_center_peers: [
        strategy: OpsCenter.ClusterStrategy.StaticNodes,
        config: [nodes: cluster_nodes, polling_interval: 15_000]
      ]
    ] ++
      if fusebox_cookie do
        [
          fusebox: [
            strategy: OpsCenter.ClusterStrategy.Fusebox,
            config: [
              nodes: fusebox_nodes,
              cookie: fusebox_cookie,
              polling_interval: 15_000
            ]
          ]
        ]
      else
        []
      end

  # Mail provider (Brevo, Postmark, or off) and From address, chosen from the
  # environment: see OpsCenter.Mailer.Provider. Mail is optional: without a
  # provider key OpsCenter runs and drops mail with a log line, so
  # password-reset and approval emails do not arrive; admins are created with
  # a release command instead.
  %{mailer: mailer_config, from: mailer_from} =
    OpsCenter.Mailer.Provider.from_env(System.get_env())

  if mailer_from, do: config(:ops_center, mailer_from: mailer_from)

  vlogs_remote =
    case System.get_env("VICTORIALOGS_REMOTE_ENDPOINTS") do
      nil ->
        []

      "" ->
        []

      endpoints ->
        endpoints
        |> String.split(",", trim: true)
        |> Enum.map(fn entry ->
          case String.split(String.trim(entry), "=", parts: 2) do
            [name, url] -> {String.trim(name), String.trim(url)}
            [url] -> {URI.parse(url).host || url, String.trim(url)}
          end
        end)
    end

  # HAProxy deriver — continuously re-syncs HAProxy backend lists from
  # declared project state via Fusebox.HAProxy.register_service/1. We
  # default to `:authoritative` so HAProxy stays in lock-step with
  # ProjectIntent + ReplicaState without an operator flag — the
  # alternative is the manifest §5.1 #2 gap where new domains 503
  # until somebody hand-edits haproxy.cfg. Operators can still flip
  # `HAPROXY_DERIVER_MODE=shadow` (or `disabled`) for incident triage.
  haproxy_deriver_mode =
    case String.downcase(System.get_env("HAPROXY_DERIVER_MODE") || "authoritative") do
      "shadow" -> :shadow
      "disabled" -> :disabled
      _ -> :authoritative
    end

  # B-625: the deriver's stale-backend self-heal (reconcile_divergence). Defaults
  # to :shadow (log the divergence, don't act) so it graduates per manifest §1.6
  # only after an operator reviews the shadow evidence and flips
  # `HAPROXY_DIVERGENCE_RECONCILE=act`. Note this path covers only DERIVER-authored
  # backends; the five fusebox-authored tenants are verified fusebox-side (B-634).
  haproxy_divergence_reconcile =
    case String.downcase(System.get_env("HAPROXY_DIVERGENCE_RECONCILE") || "shadow") do
      "act" -> :act
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-630 (graduated to :authoritative 2026-07-15): the host-storage Converger —
  # the pressure-triggered BACKSTOP GC for leaked meili `@meili-<hwm>` ZFS transport
  # snapshots (the server6 disk-full → VL-down → rsyslog-OOM class). Safe by
  # construction: fires ONLY under genuine storage pressure (pool ≥85% OR
  # meili-mount ≥90% on a fresh host-fact), reuses the tested base-protecting
  # keep-policy (`run_base_gc/2` — never destroys a confirmed incremental base),
  # re-checks `safe?`, and verifies the destroy took. Off-switch:
  # HOST_STORAGE_CONVERGER_MODE=shadow (log the would-destroy set) or =disabled.
  host_storage_converger_mode =
    case String.downcase(System.get_env("HOST_STORAGE_CONVERGER_MODE") || "authoritative") do
      "shadow" -> :shadow
      "disabled" -> :disabled
      _ -> :authoritative
    end

  # B-732 (graduated to :authoritative 2026-08-30): the lost-webhook build safety
  # net — GitHubHeadPoller compares each project's GitHub branch head against
  # `desired_source_ref` and, after a 15-min grace, enqueues the missed build via
  # BuildIntake (the SAME path the webhook uses, so the net cannot drift from the
  # primary path). Graduated on the 2026-08-30 InternalOnly incident, where a
  # steady 404 on /api/webhooks/github lost the hotfix push and the detector
  # logged the exact drift at 15:30:06 — in shadow, so nothing happened and the
  # deploy had to be forced by hand. Safe by construction: skips paused intents,
  # skips a SHA that already has a BuildArtifact and FAILS CLOSED on that check
  # (an unreadable artifact table means "already built", never a rebuild storm),
  # and BuildQueue.enqueue is idempotent on (project, source_ref) while
  # queued/building, so racing a webhook that DID land is a no-op upsert. Shadow
  # evidence before flipping: exactly 2 distinct (project, sha) pairs in the whole
  # retained window (ops_center @ 6b2ea438 2026-08-30, a tenant @ ba6cbe73
  # 2026-08-06) — it fires rarely and both were already built. Off-switch:
  # BUILD_SAFETY_NET_MODE=shadow (log "WOULD enqueue") or =disabled.
  build_safety_net_mode =
    case String.downcase(System.get_env("BUILD_SAFETY_NET_MODE") || "authoritative") do
      "shadow" -> :shadow
      "disabled" -> :disabled
      _ -> :authoritative
    end

  # B-638 (graduated to :authoritative 2026-07-16): the swap-ledger self-heal
  # Converger — abandons ORPHANED SwapAttempts (`:superseded` = a swap that
  # succeeded but left the ledger open in `:swap_drain`; `:degenerate` =
  # `previous==target`, nothing to reap) so the reconciler re-evaluates clean
  # instead of holding a phantom phase to @max_drain_seconds (2h) and paging
  # ConvergenceStuck. Safe: only abandons when a replica confirms the new VM is
  # healthy on target (superseded) or the attempt is structurally degenerate; a
  # nil/behind replica yields nothing, so an in-flight swap is never touched, and
  # any lingering old VM is swept by OrphanVmReaper. Validated live in shadow
  # 2026-07-16 (caught the exact tenant server4 `ingest` orphan + two server6
  # `parse`/`build` ghosts, zero false positives). Off-switch:
  # SWAP_LEDGER_CONVERGER_MODE=shadow (log the would-abandon set) or =disabled.
  swap_ledger_converger_mode =
    case String.downcase(System.get_env("SWAP_LEDGER_CONVERGER_MODE") || "authoritative") do
      "shadow" -> :shadow
      "disabled" -> :disabled
      _ -> :authoritative
    end

  # B-977: the `:swap_wait_haproxy` gate verifies its own work against the target
  # host's live HAProxy runtime (backend UP at the NEW VM's address) before
  # letting `swap_reap_old` stop the old VM. Default :enforce — the whole point
  # is that the reaper can no longer be released by an unverified converge (the
  # 2026-08-07 server5 blinding). SWAP_HAPROXY_VERIFY_MODE=observe reverts to
  # advancing on the converge RPC's own `:ok`; anything else is :enforce, so a
  # typo cannot silently disable the gate.
  swap_haproxy_verify_mode =
    case String.downcase(System.get_env("SWAP_HAPROXY_VERIFY_MODE") || "enforce") do
      "observe" -> :observe
      _ -> :enforce
    end

  # B-639 inc3: host-vacate orchestration Converger. Default :shadow — it surfaces
  # per-host vacate-readiness (the drain_safe rollup inc1/inc2 lack) but the
  # authoritative REAP is gated on B-629 (draining servers must be excluded from
  # placement first, or a reap just gets recreated). Graduate to authoritative
  # only once that interlock is real. VACATE_CONVERGER_MODE=authoritative|disabled.
  vacate_converger_mode =
    case String.downcase(System.get_env("VACATE_CONVERGER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-653: stale/orphan ReplicaState pruner. Default :shadow — it surfaces the
  # would-prune set (down + hours-stale + no backing VM) so the shadow log is
  # validated to name only genuine orphans before it deletes anything. Flip to
  # authoritative (env or a runtime Application.put_env) to actually reap the
  # server6 ghost + kill the degenerate-swap churn. STALE_REPLICA_REAPER_MODE.
  stale_replica_reaper_mode =
    case String.downcase(System.get_env("STALE_REPLICA_REAPER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-1011/B-696: reap Placement rows the composition no longer declares.
  # `Composition.apply_plan/2` has removed rows correctly since it was written and
  # has never had a production caller, so every role migration leaks its old rows —
  # a tenant carried server6/build + server6/parse for weeks, which put two dead
  # peers in CLUSTER_NODES and stalled B-1007's quorum gate for an hour.
  # Default :shadow. Note before flipping: removing a row changes CLUSTER_NODES ->
  # desired_config_hash -> an apply_config restart of every replica of that project.
  # Removals ONLY — create/update stay unwired until B-696's direction-of-authority
  # decision is made (the live placements have drifted from the composition on
  # purpose; a blanket apply would halve the sole sharded indexer).
  # PLACEMENT_ORPHAN_CONVERGER_MODE.
  placement_orphan_converger_mode =
    case String.downcase(System.get_env("PLACEMENT_ORPHAN_CONVERGER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-1187: does a host have room for two generations of a placement during a
  # blue-green swap? Nothing checked until now — the fleet was protected only by
  # the coincidence that every placement large enough to matter also carries a
  # sidecar and so already stopped first.
  #
  # Default :shadow, and it must stay there until the arithmetic is validated:
  # the fleet is already overcommitted on CONFIGURED memory (server4 carries
  # ~45 GiB of it on a 62 GiB host) and works fine, because most VMs never touch
  # their allocation. Flipping this before the shadow log is read would convert
  # working blue-green swaps into brief-downtime recreates fleet-wide.
  # Graduate when the log names only swaps that genuinely cannot fit.
  # HOST_CAPACITY_ADMISSION_MODE.
  host_capacity_admission_mode =
    case String.downcase(System.get_env("HOST_CAPACITY_ADMISSION_MODE") || "shadow") do
      "authoritative" -> :authoritative
      _ -> :shadow
    end

  # B-656: last-resort VM-rootfs disk-pressure recycle. Default :shadow — it logs
  # the would-recycle set (>=92% + undurable_bytes=0 + healthy peer) and the
  # pressured-but-un-flushable would-page set, acting on nothing, so the shadow log
  # is validated to only ever name genuinely flush-safe VMs (whose staged data is
  # all in S3) before it is trusted to stop a VM. DISK_PRESSURE_CONVERGER_MODE.
  disk_pressure_converger_mode =
    case String.downcase(System.get_env("DISK_PRESSURE_CONVERGER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-768: restart a patroni whose UNIT is active but which has dropped out of the
  # raft DCS — the 2026-07-28 signature (ENOSPC PANIC killed the raft tick thread;
  # `systemctl is-active` said active and Patroni logged "following a leader" while
  # the leader could not see it, so it never got a replication slot; 3 h with no
  # failover-eligible replica). Default :shadow — the shadow log must be confirmed
  # to name ONLY genuinely DCS-absent hosts, never a host we merely failed to
  # observe, before this is trusted to bounce a database. Leader-view-gated (B-446)
  # and it can never name the leader. PATRONI_MEMBER_CONVERGER_MODE.
  patroni_member_converger_mode =
    case String.downcase(System.get_env("PATRONI_MEMBER_CONVERGER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-827: restart a DECLARED :host_unit that its host reports as not active (the
  # action half of ManagedServiceDown/ControlPlaneUnitFailed — server6's haproxy
  # sat `failed` for a week and recovery was one systemctl restart nobody ran).
  # Default :shadow: the shadow log must be confirmed to name only genuinely-down
  # units before this is trusted to bounce a host service. patroni and fusebox are
  # excluded in code (single-writer + self-restart), and attempts are bounded to 3
  # per divergence at one per 10 min. MANAGED_UNIT_CONVERGER_MODE.
  managed_unit_converger_mode =
    case String.downcase(System.get_env("MANAGED_UNIT_CONVERGER_MODE") || "shadow") do
      "authoritative" -> :authoritative
      "disabled" -> :disabled
      _ -> :shadow
    end

  # B-2252: restart a host's pgbouncer whose pool is wedged (0 leader connections
  # for a database its VMs use, while other hosts hold theirs). Default
  # :authoritative (operator call, 2026-10-25): the action is a seconds-long
  # pooler bounce behind a 5-min confirm, a 30-min rate limit, 3 attempts and a
  # fleet-wide fence. PGBOUNCER_POOL_CONVERGER_MODE=shadow|disabled to back off.
  pgbouncer_pool_converger_mode =
    case String.downcase(System.get_env("PGBOUNCER_POOL_CONVERGER_MODE") || "authoritative") do
      "shadow" -> :shadow
      "disabled" -> :disabled
      _ -> :authoritative
    end

  # B-654: a heartbeat-placement app-dead recreate requires a real in-VM wedge
  # verdict (app self-reports :degraded + stalled/producers-down + db-up), NOT mere
  # clock-silence — so a busy indexer that goes app-quiet during a long index/parse
  # job is never recreated (the 2026-07-19 server6 churn / B-648 non-indexing). Set
  # HEARTBEAT_RECREATE_REQUIRES_VERDICT=false to fall back to the legacy clock-only
  # behavior if the verdict signal is ever untrustworthy.
  heartbeat_recreate_requires_verdict =
    System.get_env("HEARTBEAT_RECREATE_REQUIRES_VERDICT") != "false"

  # Global cluster IP routing override for HAProxy backends. Per-project
  # `use_cluster_ip` on the Project model is the primary control — set it
  # to `true` for projects whose VMs were booted with hash-derived cluster
  # IPs (ops_center, a tenant). This env var forces cluster IP routing ON
  # for ALL projects regardless of their per-project flag — use it as a
  # temporary override during migration or incident triage.
  haproxy_cluster_ip_routing =
    System.get_env("HAPROXY_CLUSTER_IP_ROUTING") in ["true", "1", "yes"]

  # In-VM ops_center_runtime bootstrap callback URL — pushed into VMs at
  # start time as `/run/ops/endpoint`. The presence of this file is
  # the implicit switch that tells `OpsCenter.Runtime.Secrets.bootstrap!/0`
  # to take over secret loading from the legacy env file. Same physical
  # endpoint as the build-agent callback today, but kept distinct so
  # a future split (e.g. dedicated VM-bootstrap port) doesn't ripple
  # through both call sites.
  #
  # Falls back to deriving from the local eth0 IP when VM_CALLBACK_URL is
  # not set (e.g. reconciler-driven env regen before the secret rotates).
  # Inlined here because `defp` is illegal at top-level in a config file.
  vm_callback_url =
    System.get_env("VM_CALLBACK_URL") ||
      case :inet.getifaddrs() do
        {:ok, ifs} ->
          eth0_ip =
            Enum.find_value(ifs, fn
              {~c"eth0", opts} ->
                Enum.find_value(opts, fn
                  {:addr, {a, b, c, d}} -> "#{a}.#{b}.#{c}.#{d}"
                  _ -> nil
                end)

              _ ->
                nil
            end)

          if is_binary(eth0_ip) and eth0_ip != "", do: "http://#{eth0_ip}:4000"

        _ ->
          nil
      end

  # B-1037: B-011's isolation is ECTO-side only, and that is not where the
  # connections ran out. `OpsCenter.Repo` and `ControlPlaneRepo` both resolve to
  # the same PgBouncer *database entry*, and PgBouncer keys its server pools on
  # `(database, user)` — so one `default_pool_size = 50` pool backs both. On
  # 2026-08-09 a migration pile-up took 36 of those 50 slots and the reconciler
  # starved anyway, holding its own private 5-connection Ecto pool the whole
  # time. Third incident whose blast radius was set by a shared pool
  # (2026-05-03, 2026-07-26, 2026-08-09).
  #
  # Pointing the control plane at a PgBouncer ALIAS for the same physical
  # database (`ops_center_cp` → `dbname=ops_center`) gives it a genuinely
  # separate server pool, because the alias is a different `database` in the
  # pool key. Same credentials, same data, its own connections.
  #
  # OPT-IN by design. If this defaulted to the alias, a control plane deployed
  # before the PgBouncer half of the change would fail to connect and take
  # itself down — the code must not assume an Ansible run has happened. Set
  # `CONTROL_PLANE_DB_ALIAS=ops_center_cp` (Tier-3 plaintext config: it is a
  # pool name, not a credential — the password still comes from DATABASE_URL)
  # once `pgbouncer_extra_pools` is applied. Clearing the key reverts.
  control_plane_url =
    case System.get_env("CONTROL_PLANE_DB_ALIAS") do
      alias_name when is_binary(alias_name) and alias_name != "" ->
        database_url |> URI.parse() |> Map.put(:path, "/" <> alias_name) |> URI.to_string()

      _ ->
        database_url
    end

  # B-1448 (SEC-09/SEC-10): the host-privileged provisioning path
  # (MissionLive provision → ProvisionWorker → SshProvisioner) is CLOSED
  # unless an explicit, time-limited break-glass window is set. The window
  # expires by clock even if the variable stays set. Set
  # PROVISIONING_BREAK_GLASS_UNTIL=<ISO8601> to open one deliberately.
  provisioning_break_glass_until =
    case System.get_env("PROVISIONING_BREAK_GLASS_UNTIL") do
      nil ->
        nil

      value ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> dt
          _ -> nil
        end
    end

  # B-1613: the OTHER ops_center hosts' VictoriaLogs (FLEET_SERVERS minus this
  # server minus the non-target remotes). Normally reached over erpc through the
  # peer ops_center node; `query_cluster/2` falls back to these over HTTP when a
  # peer node is NOT connected, so a split cluster reads the whole fleet instead
  # of silently half of it (2026-09-27: 17 days of a frozen env left the
  # replicas unclustered and every log read half-blind).
  vlogs_remote_names = Enum.map(vlogs_remote, &elem(&1, 0))
  own_server = System.get_env("SERVER_NAME")

  vlogs_peers =
    fleet_servers
    |> Enum.reject(&(&1 == own_server or &1 in vlogs_remote_names))
    |> Enum.flat_map(fn name ->
      case OpsCenter.Topology.pgbouncer_ip(name) do
        nil -> []
        ip -> [{name, "http://#{ip}:9428"}]
      end
    end)

  # OpsCenter.Runtime — hot code upgrades + observability (health, metrics, syslog)
  #
  # `/health`'s HTTP STATUS answers one question: is Phoenix bound? That rule
  # (Playbook P6, Incident 2026-05-18) stands — HAProxy uses /health as a
  # liveness probe, and a DB check folded into the status means a Patroni blip
  # yanks the backend for ~30s of user-visible 503s.
  #
  # The old note here said custom checks CANNOT be registered because
  # HealthPlug folds them into the top-level status. That stopped being true in
  # ops_center_runtime 0.5.0 (2026-05-25), which made custom checks
  # informational-by-default — exactly the follow-up Incident 2026-05-18 asked
  # for ("until the HealthPlug is changed, the safe behaviour is to not
  # register DB checks at all"). We run 0.6.0. The config never caught up with
  # the fix, so the reason for `health_checks: []` had been stale for 14 months.
  #
  # So: the DB check is registered for OBSERVABILITY only. In :informational
  # mode it appears in the response body's `checks` map and does NOT affect
  # `status` or the HTTP code. This matters because on 2026-07-26 the control
  # plane was blind for 8 minutes while /health returned 200 throughout — it
  # does not touch the DB, so every external signal said healthy.
  #
  # `custom_checks_mode` is set EXPLICITLY rather than relying on the library
  # default: this is a load-bearing safety property, and it should not silently
  # change if the dependency's default ever moves again.
  # B-4731: OpsCenter Runtime (formerly the internal codename lib) config.
  runtime_lib_config = [
    auth_token: System.get_env("UPGRADE_AUTH_TOKEN"),
    pubsub: OpsCenter.PubSub,
    otp_app: :ops_center,
    release_lib: "/opt/app/lib",
    health_path: "/health",
    metrics_path: "/metrics",
    custom_checks_mode: :informational,
    health_checks: [OpsCenter.HealthChecks.Database]
  ]

  # B-1449 (SDK-01a): the /runtime-upgrade hot-code-replacement route is gated
  # OFF by default — its bearer credential is a shared value carried by three
  # projects' env files (PROD-03), and the path bypasses ProjectIntent,
  # artifact identity, swap gates and audit. Flip only deliberately via the
  # control plane's own env: OPS_CENTER_RUNTIME_ENABLED=true.
  # Disabled requests 404 with an audit line.
  runtime_upgrade_enabled =
    String.downcase(System.get_env("OPS_CENTER_RUNTIME_ENABLED") || "false") == "true"

  # B-4730: ticketing providers. Default :local (DB is the record).
  # Per-project overrides live in Project.config["ticket_provider"];
  # repo/project-key maps are JSON envs so orgs configure them from
  # their mgmt fork's deployment env, never from core code.
  ticket_provider =
    case System.get_env("TICKET_PROVIDER") do
      "github" -> :github
      "jira" -> :jira
      "none" -> :none
      _ -> :local
    end

  decode_json_map = fn
    nil -> %{}
    "" -> %{}
    json -> Jason.decode!(json)
  end

  config :libcluster, topologies: topologies

  # B-011: Dedicated 5-connection pool for control-plane queries
  # (Reconciler.Loop, HAProxyDeriver, PruneOrphanedIntents). Isolation
  # prevents a user-traffic spike from starving the reconciler and vice
  # versa — belt-and-suspenders against the 2026-05-03 cascade.
  config :ops_center, OpsCenter.ControlPlaneRepo,
    url: control_plane_url,
    pool_size: String.to_integer(System.get_env("CONTROL_PLANE_POOL_SIZE") || "5"),
    queue_target: String.to_integer(System.get_env("DB_QUEUE_TARGET") || "500"),
    queue_interval: String.to_integer(System.get_env("DB_QUEUE_INTERVAL") || "5000"),
    socket_options: maybe_ipv6

  config :ops_center, OpsCenter.Infrastructure.AnsibleRunner, peer_server_ip: System.get_env("PEER_SERVER_IP")

  # Firecracker VM management — Fusebox RPC + SSH for provisioning
  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :ops_center, OpsCenterWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :ops_center, OpsCenterWeb.Endpoint,
  config :ops_center, OpsCenter.Infrastructure.FirecrackerManager,
    host_ssh_key: System.get_env("FC_HOST_SSH_KEY") || "/root/.ssh/host_key",
    host_ssh_user: System.get_env("FC_HOST_SSH_USER") || "root",
    default_host: System.get_env("FC_DEFAULT_HOST") || "172.20.1.1",
    build_vm_ip: System.get_env("FC_BUILD_VM_IP") || "172.20.1.11",
    # GitHub OAuth App (optional — needed for automated deploy key + webhook setup)
    #       force_ssl: [hsts: true]
    #
    # Check `Plug.SSL` for all available options in `force_ssl`.
    # B-171: built from FLEET_SERVERS (see above) so configured_servers/0 and
    # the per-server lookups cover every registered host (index-derived, with
    # per-host env pins).
    hosts: Map.new(fleet_servers, &{&1, fc_host_for.(&1)}),
    wireguard_ips: Map.new(fleet_servers, &{&1, fc_wireguard_ip_for.(&1)}),
    fusebox_mgmt_ips: Map.new(fleet_servers, &{&1, fusebox_mgmt_ip_for.(&1)}),
    fusebox_cookie: System.get_env("FUSEBOX_COOKIE")

  config :ops_center, OpsCenter.Infrastructure.GitHubClient,
    # Backups run on the database host via systemd timer + db-backup script.
    # OpsCenter triggers/monitors backups via SSH to the host.
    client_id: System.get_env("GITHUB_CLIENT_ID"),
    client_secret: System.get_env("GITHUB_CLIENT_SECRET")

  # B-170: the VictoriaMetrics / Prometheus query path is retired — host
  # CPU/mem/disk now arrive on the fusebox bare-metal heartbeat and are
  # persisted as per-server Metric rows by the heartbeat controller.
  config :ops_center, OpsCenter.Mailer, mailer_config

  config :ops_center, OpsCenter.Repo,
    # ssl: true,
    url: database_url,
    types: OpsCenter.PostgrexTypes,
    # Pool sizing balances two pressures:
    #   * High: reconciler bursts (ReconcilerShadowRun + Reactive Loop
    #     fanning across all (project, server) pairs every minute) +
    #     in-flight phased-swap RPCs holding checkouts. With pool=15
    #     the internal API returns HTTP 500 with DBConnection
    #     queue_timeout under deploy-cascade load.
    #   * Low: Postgrex SCRAM auth has a LockedCache shared across
    #     pool init. With pool=30 we observed live 2026-05-03 a boot-
    #     time race where the cache process died under 30 concurrent
    #     authentications, all initial connections crashed, and the
    #     MigrationRunner timed out — putting the BEAM in a restart
    #     loop. pool=20 split the difference.
    # Widen queue_target/interval so transient bursts don't reject
    # in-flight requests; the larger window has no startup cost.
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "20"),
    queue_target: String.to_integer(System.get_env("DB_QUEUE_TARGET") || "500"),
    queue_interval: String.to_integer(System.get_env("DB_QUEUE_INTERVAL") || "5000"),
    socket_options: maybe_ipv6

  config :ops_center, OpsCenter.Vault,
    keyring: cloak_keys,
    ciphers:
      if(cloak_key in [nil, ""],
        do: [],
        else: [
          default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V1", key: Base.decode64!(cloak_key)}
        ]
      )

  config :ops_center, OpsCenter.VictoriaLogs.Client,
    url: System.get_env("VICTORIALOGS_URL") || "http://127.0.0.1:9428",
    remote_endpoints: vlogs_remote,
    peer_endpoints: vlogs_peers,
    # B-3079: select lives on the store's authenticated :9429 listener; :9428
    # is insert-only. Unset password = the legacy unauthenticated path.
    select_port: 9429,
    select_password: System.get_env("VICTORIALOGS_SELECT_PASSWORD")

  config :ops_center, OpsCenter.VictoriaLogs.Logger, level: :info

  config :ops_center, OpsCenterWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base,
    check_origin: ["https://#{host}"],
    force_ssl: [hsts: true, max_age: 31_536_000]

  config :ops_center, :addon_edge_mounts, System.get_env("ADDON_EDGE_MOUNTS") == "true"

  # B-1611: agent proposal graduation. `shadow` (default) annotates every guarded
  # executable proposal with the would-be verdict + the tool's track record;
  # `authoritative` approves by policy ONLY the tools listed in
  # AGENT_AUTO_APPROVE_TOOLS (comma-separated, e.g. "recycle_vm"); `off` does
  # nothing. Kept as strings: runtime.exs runs before the app's modules (and
  # their atoms) load, so String.to_existing_atom here would silently drop them.
  config :ops_center, :agent_auto_approve,
    mode:
      (case String.downcase(System.get_env("AGENT_AUTO_APPROVE_MODE") || "shadow") do
         "authoritative" -> :authoritative
         "off" -> :off
         _ -> :shadow
       end),
    tools:
      (System.get_env("AGENT_AUTO_APPROVE_TOOLS") || "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1),
    # B-4845: shadow is annotate-only. "approve" keeps the policy-class
    # approvals (dry runs, replayed applies, allowlisted acks, ...) in shadow.
    shadow_policy_approvals: System.get_env("AGENT_AUTO_APPROVE_SHADOW_POLICY") == "approve"

  # B-445 §D10: dispatch `:swap_reap_old` to `OpsCenter.Jobs.SwapReapWorker`
  # instead of blocking the reconciler tick on a 30s-timeout RPC held inside
  # the actuation transaction. Set ASYNC_SWAP_REAP=false to reap inline again
  # (the pre-B-445 behaviour) if a swap ever converges while the outgoing VM
  # is still running and the Oban path is suspect.
  config :ops_center,
         :async_swap_reap,
         System.get_env("ASYNC_SWAP_REAP") != "false"

  config :ops_center,
         :build_agent_callback_url,
         System.get_env("BUILD_AGENT_CALLBACK_URL") ||
           System.get_env("OPS_CENTER_PUBLIC_URL") ||
           "https://ops-center.example.org"

  # B-1452/B-4841: whether the build-queue / artifact-registration endpoints
  # accept the shared INTERNAL_API_TOKEN. Default `refuse`: the build worker
  # authenticates with its :build_worker grant (OPS_CENTER_BUILD_TOKEN).
  # BUILD_API_SHARED_BEARER=allow is a migration switch for older installs.
  config :ops_center,
         :build_api_shared_bearer,
         (case String.downcase(System.get_env("BUILD_API_SHARED_BEARER") || "refuse") do
            "allow" -> :allow
            _ -> :refuse
          end)

  config :ops_center, :build_safety_net_mode, build_safety_net_mode

  # B-4841: per-placement capability grants are the default for every
  # project (no shared bearer in tenant VM envs). CAPABILITY_GRANTS_DEFAULT=
  # disabled restores the old per-project opt-in for installs migrating from it.
  config :ops_center,
         :capability_grants_default,
         (case String.downcase(System.get_env("CAPABILITY_GRANTS_DEFAULT") || "enabled") do
            "disabled" -> :disabled
            _ -> :enabled
          end)

  # B-5061: add-on path mounts on core's own host (e.g. /agents). The project
  # whose edge backend serves the env entry's mount; the hosts the mounts live
  # on (default: the endpoint host); and the master switch, off until the
  # mount security review (B-5064) passes.
  config :ops_center, :coding_agent_edge_project, System.get_env("CODING_AGENT_EDGE_PROJECT")

  config :ops_center,
         :coding_agent_forward_caller_credential,
         System.get_env("CODING_AGENT_FORWARD_CALLER_CREDENTIAL") == "true"

  config :ops_center, :coding_agent_token, System.get_env("CODING_AGENT_TOKEN")

  # Optional external coding-agent service (approvals/pulse surfaces). Off
  # unless CODING_AGENT_URL is set. OpsCenter authenticates with its own
  # dedicated credential; the caller's credential is forwarded only when the
  # legacy compatibility switch is on. FORGE_API_URL is read as a legacy alias.
  config :ops_center,
         :coding_agent_url,
         System.get_env("CODING_AGENT_URL") || System.get_env("FORGE_API_URL")

  if hosts = System.get_env("ADDON_MOUNT_HOSTS") do
    config :ops_center,
           :addon_mount_hosts,
           hosts |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  end

  # B-022 (partial): pg_notify listener URL. Must be a persistent session
  # connection (not PgBouncer in transaction mode). Set DATABASE_DIRECT_URL to
  # bypass PgBouncer if needed; otherwise defaults to DATABASE_URL.
  # The `ecto://` scheme is normalised to `postgres://` by the listener.
  config :ops_center,
         :database_notifications_url,
         System.get_env("DATABASE_DIRECT_URL") || database_url

  # Default Discord webhook URL for system-wide notifications
  config :ops_center,
         :discord_webhook_url,
         System.get_env("DISCORD_WEBHOOK_URL")

  config :ops_center, :disk_pressure_converger_mode, disk_pressure_converger_mode

  # B-160: optional Expo Push API access token. Unauthenticated sends to
  # exp.host work but sit in a shared rate-limit pool; a token from the Expo
  # account attaches as a bearer in OpsCenter.Agent.MobilePush.
  config :ops_center,
         :expo_push_access_token,
         System.get_env("EXPO_PUSH_ACCESS_TOKEN")

  # B-2829 (H9-P2): the fleet SSH USER CA private key — ops_center signs
  # short-lived ops-agent host-SSH certs with it (POST /api/internal/ssh-cert).
  # Delivered via the ops_center project's BUNDLE secret binding
  # (FLEET_SSH_USER_CA) so it is applied in-memory at boot and never touches
  # disk. Missing/unset → the ssh-cert endpoint fails closed with 503; every
  # other part of ops_center is unaffected.
  config :ops_center,
         :fleet_ssh_user_ca,
         System.get_env("FLEET_SSH_USER_CA")

  config :ops_center,
         :github_webhook_secret,
         System.get_env("GITHUB_WEBHOOK_SECRET")

  config :ops_center, :haproxy_cluster_ip_routing, haproxy_cluster_ip_routing
  config :ops_center, :haproxy_deriver_mode, haproxy_deriver_mode
  config :ops_center, :haproxy_divergence_reconcile, haproxy_divergence_reconcile
  config :ops_center, :heartbeat_recreate_requires_verdict, heartbeat_recreate_requires_verdict
  config :ops_center, :host_capacity_admission_mode, host_capacity_admission_mode

  # B-4837: the host sshd port named in mint_host_ssh_cert's usage text.
  config :ops_center, :host_ssh_port, String.to_integer(System.get_env("HOST_SSH_PORT") || "22")
  config :ops_center, :host_storage_converger_mode, host_storage_converger_mode

  # Shared secret for Build Agent -> OpsCenter internal API
  config :ops_center,
         :internal_api_token,
         System.get_env("INTERNAL_API_TOKEN")

  config :ops_center, :managed_unit_converger_mode, managed_unit_converger_mode

  # B-637: force-reap bound for a `:drain_when_idle` swap awaiting drain_safe
  # (was a hardcoded 9000s/2h; default now 3600s/1h). Raise fleet-wide for a
  # workload with genuinely long drains, or lower during incident triage.
  config :ops_center,
         :max_drain_seconds,
         String.to_integer(System.get_env("MAX_DRAIN_SECONDS") || "3600")

  # Meilisearch master key (same on both servers, from Ansible vault).
  # Used by MeilisearchSyncCheck to query /stats for sync-lag alerting.
  config :ops_center,
         :meilisearch_master_key,
         System.get_env("MEILISEARCH_MASTER_KEY")

  config :ops_center, :patroni_member_converger_mode, patroni_member_converger_mode

  # B-3045: the reboot wave's planned Patroni switchover authenticates to the
  # REST API's write endpoints (B-2030 basic auth; reads stay open). Same value
  # as Ansible's vault_patroni_restapi_password. Unset => the wave refuses the
  # leader with :no_restapi_credential instead of trying.
  config :ops_center, :patroni_switchover,
    user: System.get_env("PATRONI_RESTAPI_USER") || "patroni",
    password: System.get_env("PATRONI_RESTAPI_PASSWORD")

  config :ops_center, :pgbouncer_pool_converger_mode, pgbouncer_pool_converger_mode
  config :ops_center, :placement_orphan_converger_mode, placement_orphan_converger_mode

  # B-4852: tenant DB query broker. `_ro` uses its own stored credential;
  # PROJECT_QUERY_SHARED_PASSWORD=true keeps the old shared-password lookup
  # until an install has rotated. TLS: off | require | verify.
  config :ops_center,
         :project_query_shared_password,
         System.get_env("PROJECT_QUERY_SHARED_PASSWORD") == "true"

  config :ops_center,
         :project_query_ssl,
         (case System.get_env("PROJECT_QUERY_DB_SSL", "off") do
            "require" -> :require
            "verify" -> :verify
            _ -> :off
          end)

  config :ops_center, :project_query_ssl_cacertfile, System.get_env("PROJECT_QUERY_DB_CA_FILE")
  config :ops_center, :provisioning_break_glass_until, provisioning_break_glass_until

  # B-4729 scrub: per-install public identity from env (see OpsCenter.Site).
  config :ops_center,
         :public_url,
         System.get_env("OPS_CENTER_PUBLIC_URL") || "https://ops-center.example.org"

  # Runtime certificates: certbot runs through a sudo rule that pins --email
  # and --http-01-port to the inventory's haproxy_acme_* values, so the control
  # plane must pass exactly those (OpsCenter.Site / CertIssuer defaults match
  # the role's placeholders).
  if acme_email = System.get_env("ACME_EMAIL") do
    config :ops_center, :acme_email, acme_email
  end

  if acme_port = System.get_env("ACME_HTTP01_PORT") do
    config :ops_center, :acme_http01_port, String.to_integer(acme_port)
  end

  # RebootCampaign (2026-10-03): raises rolling kernel-reboot proposals one host
  # at a time. REBOOT_CAMPAIGN_MODE = off (default) | propose (a human approves
  # each real reboot) | authoritative (starts/dispatches only inside
  # REBOOT_CAMPAIGN_WINDOW_UTC, "start-end" hours, default 14-17). A live reboot
  # additionally needs REBOOT_RUNG_MODE=authoritative.
  config :ops_center, :reboot_campaign,
    mode:
      (case String.downcase(System.get_env("REBOOT_CAMPAIGN_MODE") || "off") do
         "propose" -> :propose
         "authoritative" -> :authoritative
         _ -> :off
       end),
    window_utc:
      (case String.split(System.get_env("REBOOT_CAMPAIGN_WINDOW_UTC") || "14-17", "-") do
         [a, b] -> {String.to_integer(String.trim(a)), String.to_integer(String.trim(b))}
         _ -> {14, 17}
       end)

  # B-1539 slice 4b: an approved, non-dry-run reboot_host proposal reboots a
  # host ONLY in authoritative mode; the default refuses (:reboot_actuation_disabled).
  config :ops_center,
         :reboot_rung_mode,
         if(System.get_env("REBOOT_RUNG_MODE") == "authoritative",
           do: :authoritative,
           else: :dry_run_only
         )

  config :ops_center, :runtime_upgrade_enabled, runtime_upgrade_enabled
  config :ops_center, :runtime_upgrade_enabled, runtime_upgrade_enabled

  # B-4837: optional comma-separated CIDR list baked into every minted host
  # cert as `source-address`, so a leaked cert only works from the management
  # network. Unset → no source restriction (set it for any real install).
  config :ops_center,
         :ssh_cert_source_address,
         System.get_env("SSH_CERT_SOURCE_ADDRESS")

  config :ops_center, :stale_replica_reaper_mode, stale_replica_reaper_mode
  config :ops_center, :swap_haproxy_verify_mode, swap_haproxy_verify_mode
  config :ops_center, :swap_ledger_converger_mode, swap_ledger_converger_mode
  config :ops_center, :topology_cache_file, System.get_env("TOPOLOGY_CACHE_FILE")

  # B-1816: UnitRestartCampaign raises one restart_host_unit proposal at a time
  # for hosts whose plan owes a restart_units step. UNIT_RESTART_CAMPAIGN_MODE =
  # off (default) | propose. Approval stays guarded unless restart_host_unit is
  # listed in AGENT_AUTO_APPROVE_TOOLS.
  config :ops_center, :unit_restart_campaign,
    mode:
      (case String.downcase(System.get_env("UNIT_RESTART_CAMPAIGN_MODE") || "off") do
         "propose" -> :propose
         _ -> :off
       end)

  # Shared token for triggering hot code upgrades on running VMs
  config :ops_center,
         :upgrade_auth_token,
         System.get_env("UPGRADE_AUTH_TOKEN")

  # B-4846: whether every platform :user is a fleet operator (sees all
  # projects, host logs, HAProxy, ...). Default "member": a :user sees the
  # projects it is a member of. USER_ROLE_SCOPE=fleet for single-team installs.
  config :ops_center,
         :user_role_scope,
         if(System.get_env("USER_ROLE_SCOPE") == "fleet", do: :fleet, else: :member)

  config :ops_center, :vacate_converger_mode, vacate_converger_mode

  config :ops_center,
         :vm_callback_url,
         vm_callback_url

  # B-4732: MariaDB/Redis host-service admin endpoints (JSON env):
  #   MARIADB_HOSTS_JSON='{"compute1":{"host":"172.20.1.1","port":3306,"user":"root","password":"…"}}'
  #   REDIS_HOSTS_JSON='{"compute1":{"host":"172.20.1.1","port":6380}}'
  # B-5085: Redis ports are each host's direct container port (not the
  # HAProxy frontend), and admin calls log in as opscenter-admin with
  # REDIS_ADMIN_PASSWORD (a bound secret, never inside the JSON).
  # B-2: the installation's fleet declaration (servers' class + capabilities,
  # role host lists) for OpsCenter.Release's seeds. Plaintext project config,
  # set with set_config_key. Unset keeps the old behaviour (no seed); an
  # invalid declaration fails the boot with the reason.
  if fleet_seed = OpsCenter.FleetSeed.decode!(System.get_env("FLEET_SEED_JSON")) do
    config :ops_center, :fleet_seed, fleet_seed
  end

  config :ops_center,
    mariadb_hosts: decode_json_map.(System.get_env("MARIADB_HOSTS_JSON")),
    redis_hosts: decode_json_map.(System.get_env("REDIS_HOSTS_JSON")),
    redis_admin_password: System.get_env("REDIS_ADMIN_PASSWORD")

  config :ops_center,
    ticket_provider: ticket_provider,
    ticketing_github_token: System.get_env("GITHUB_TOKEN"),
    ticketing_github_repos: decode_json_map.(System.get_env("TICKET_GITHUB_REPOS")),
    ticketing_jira_base_url: System.get_env("JIRA_BASE_URL"),
    ticketing_jira_email: System.get_env("JIRA_EMAIL"),
    ticketing_jira_token: System.get_env("JIRA_API_TOKEN"),
    ticketing_jira_projects: decode_json_map.(System.get_env("TICKET_JIRA_PROJECTS")),
    ticketing_jira_default_project: System.get_env("TICKET_JIRA_DEFAULT_PROJECT"),
    ticketing_webhook_secret: System.get_env("TICKET_WEBHOOK_SECRET"),
    ticketing_webhook_token: System.get_env("TICKET_WEBHOOK_TOKEN")

  config :ops_center,
    # Reconciler cutover (Phase 4 of docs/future-architecture.md).
    #
    # Default stays :shadow so a fresh deploy without the env var keeps
    # logging decisions without acting. Set RECONCILER_MODE=authoritative
    # to wire the actuator and let the reconciler call apply_version /
    # apply_config on Fusebox. Pre-flight gates inside the actuator refuse
    # to act unless the artifact is :ready and present_on the target server.
    token_signing_secret:
      System.get_env("TOKEN_SIGNING_SECRET") ||
        raise("Missing environment variable `TOKEN_SIGNING_SECRET`!"),
    # OAuth 2.1 authorization server (B-1265). Issuer is the public origin;
    # the resource identifier is the /api/v1 API access tokens are minted
    # for (RFC 8707 audience). The signing secret is separate from
    # TOKEN_SIGNING_SECRET so a leak of one does not mint the other.
    oauth2_issuer_url: "https://#{host}",
    oauth2_resource_url: "https://#{host}/api/v1",
    oauth2_signing_secret:
      System.get_env("OAUTH2_SIGNING_SECRET") ||
        raise("Missing environment variable `OAUTH2_SIGNING_SECRET`!")

  config :ops_center_runtime, runtime_lib_config

  case System.get_env("RECONCILER_MODE") do
    "authoritative" ->
      config :ops_center,
        reconciler_mode: :authoritative,
        reconciler_actuator: OpsCenter.ControlPlane.Reconciler.Actuators.Fusebox

    _ ->
      config :ops_center, reconciler_mode: :shadow
  end

  # B-396 (manifest §5.1 #32c): the :unplace drain→stop actuation, an off-switch
  # layered UNDER the global reconciler mode (Actuator.unplace_authoritative?/0
  # needs both). Default :shadow keeps removal visible-but-inert on /drift;
  # PLACEMENT_UNPLACE_MODE=authoritative lets the reconciler stop VMs whose
  # server left the desired set (gated upstream by the peer-serving guard and
  # the HAProxy drain gate).
  case System.get_env("PLACEMENT_UNPLACE_MODE") do
    "authoritative" -> config :ops_center, placement_unplace_mode: :authoritative
    _ -> config :ops_center, placement_unplace_mode: :shadow
  end
end

if extra = System.get_env("OPS_CENTER_EXTRA_CONFIG") do
  for {app, kv} <- Config.Reader.read!(extra), do: config(app, kv)
end

# Deployment-specific settings that have no env-var shape (per-project env
# profiles, legacy role names, retired managed services, …) live in an
# optional Elixir config file kept in the organisation's private fork.
