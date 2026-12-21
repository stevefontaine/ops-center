defmodule OpsCenter.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  alias OpsCenter.Domain.ContainerBinding
  alias OpsCenter.Domain.ManagedService
  alias OpsCenter.Domain.Project
  alias OpsCenter.Domain.Secret
  alias OpsCenter.Domain.Server
  alias OpsCenter.Infrastructure.GitHubProvisioner

  @app :ops_center

  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(
          repo,
          &Ecto.Migrator.run(&1, :up, all: true),
          migration_connect_opts()
        )
    end

    migrate_bindings_to_bundle()

    # B-3215: a declaration in @managed_services is not a declaration in prod
    # until the DB rows exist. Seeding used to be a runbook-only manual `eval`,
    # so a deploy that added a row left the code and DB disagreeing until someone
    # remembered to run it (victorialogs-insert.service was added in B-3079 and
    # kept raising undeclared_unit on all four hosts for days). Make it part of
    # the deploy. seed_managed_services/0 owns its own with_repo and is
    # idempotent, so this is safe on every boot and needs no second writer.
    seed_managed_services()

    # B-2: same reasoning for the declared fleet (FLEET_SEED_JSON). Merge-only
    # and idempotent, never creates rows; without a declaration it updates
    # nothing. Hand-registered servers get their class + capabilities on the
    # next deploy instead of keeping `metadata: {}` for good.
    seed_server_classes()
  end

  # B-733: bound the migration connection so a stuck or abandoned migrate
  # cannot wedge every subsequent deploy.
  #
  # This protection was written for example_app after the 2026-06-25 exampleapp
  # outage and **was never ported here**. On 2026-07-26 ops_center hit the same
  # shape from a different trigger: a build_agent recreate swap stopped the VM
  # mid-migrate, leaving the connection `idle in transaction` holding
  # `LOCK TABLE schema_migrations IN SHARE UPDATE EXCLUSIVE MODE`. With
  # `lock_timeout = 0` the reconciler's retries piled ~39 more waiters behind
  # it, exhausting the Ecto pool and blinding fleet heartbeats for ~8 minutes.
  #
  #   * lock_timeout — a migrate that cannot take the `schema_migrations` lock
  #     within 90 s FAILS FAST AND LOUD (the deploy raises) instead of blocking
  #     forever behind a stuck holder. This is what makes the pile-up
  #     impossible: the second waiter errors out rather than joining a queue
  #     that only ever grows. Without it, every retry adds a waiter and the
  #     retries are what turn one stuck lock into an outage.
  #
  #   * idle_in_transaction_session_timeout — if THIS migrate is the one
  #     abandoned mid-transaction (its VM stopped during a swap — exactly
  #     2026-07-26), Postgres terminates the connection after 120 s, RELEASING
  #     the lock so the next deploy is not stuck. A real migration runs active
  #     DDL and is never idle-in-transaction for minutes, so 120 s only ever
  #     catches a genuinely abandoned connection. The cluster-wide default
  #     (5 min) failed to clear the 2026-06-25 holder, which is why it is
  #     pinned explicitly and tighter here.
  #
  # Note both halves matter and they fix different ends: `lock_timeout` stops
  # THIS migrate from becoming a waiter, `idle_in_transaction_session_timeout`
  # stops it from becoming a holder. B-733's quiesce makes the abandonment less
  # likely; these bound the damage when it happens anyway.
  #
  # example_app additionally pins a migration ROLE (its web and ingest
  # deployments connect as different roles, so table ownership depended on
  # deploy order). ops_center has a single deploy role, so that half is
  # deliberately not ported.
  #
  # B-1037 (2026-08-09): the two SETs above are SESSION-level, and in prod every
  # connection goes through PgBouncer in `pool_mode = transaction`
  # (`DATABASE_URL` targets :6432). Under transaction pooling a standalone `SET`
  # is its own implicit transaction: PgBouncer hands the server connection back
  # to the pool when it commits, so the migration transaction that follows can
  # land on a DIFFERENT backend — one still carrying `lock_timeout = 0`. The
  # bound was therefore never in effect on the connection that actually took the
  # lock, and on 2026-08-09 an abandoned holder sat `idle in transaction` for
  # 519 s (4x the 120 s cap) while 35 waiters piled up behind it, exhausting the
  # shared PgBouncer pool and blinding fleet heartbeats for ~7 minutes. That was
  # the THIRD occurrence of this shape (2026-06-25 exampleapp, 2026-07-26
  # ops_center) and the first two fixes were both inert for this reason.
  #
  # The fix is to migrate over a DIRECT session connection that does not cross a
  # transaction pooler, so `after_connect` means what it says. `session_url/0`
  # prefers `DATABASE_DIRECT_URL` — the same escape hatch B-022 added for the
  # pg_notify listener, for exactly this reason.
  @migration_pool_ports [6432]

  @doc false
  # Public so `OpsCenter.Startup.MigrationRunner` — the second migration path,
  # which runs on every boot — shares one definition of "how we connect to
  # migrate". The two drifting apart is what left B-733 half-applied.
  def migration_connect_opts do
    case session_url() do
      nil ->
        # No URL to override with (dev/test configure host/database directly).
        # Fall through to the repo's own config, as before.
        [after_connect: &set_migration_timeouts/1]

      url ->
        warn_if_pooled(url)
        [url: url, after_connect: &set_migration_timeouts/1]
    end
  end

  @doc false
  # Prefer an explicit direct-to-Postgres URL. Falls back to the repo's own URL,
  # so a deployment that has not yet set DATABASE_DIRECT_URL keeps migrating
  # exactly as before — but loudly, via warn_if_pooled/1.
  def session_url do
    System.get_env("DATABASE_DIRECT_URL") || Keyword.get(OpsCenter.Repo.config(), :url)
  end

  # The failure this guards is SILENCE: two prior fixes shipped green and did
  # nothing, because nothing ever checked that the bound reached the database.
  # If we are about to migrate through a pooler, say so at :error level.
  defp warn_if_pooled(url) do
    case URI.parse(url) do
      %URI{port: port} when port in @migration_pool_ports ->
        require Logger

        Logger.error("""
        MIGRATION SAFETY: migrating over port #{port}, which is PgBouncer in \
        transaction-pooling mode. The lock_timeout / \
        idle_in_transaction_session_timeout bounds set in after_connect will \
        NOT reliably apply to the migration transaction, so an abandoned \
        migrate can wedge every subsequent deploy (B-1037). \
        Set DATABASE_DIRECT_URL to a direct Postgres URL on the Patroni leader.\
        """)

      _ ->
        :ok
    end
  end

  defp set_migration_timeouts(conn) do
    Postgrex.query!(conn, "SET lock_timeout = '90s'", [])
    Postgrex.query!(conn, "SET idle_in_transaction_session_timeout = '120s'", [])
    :ok
  end

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Seeds the hot code upgrade token into the secret store and creates
  container bindings for opt-in projects only.

  Usage:
    bin/ops_center eval "OpsCenter.Release.setup_upgrade_token()"

  This reads UPGRADE_AUTH_TOKEN from the environment and:
  1. Stores it as a secret (service: "system", key: "upgrade_auth_token")
  2. Creates an UPGRADE_AUTH_TOKEN binding only for projects whose config
     carries `"OPS_CENTER_RUNTIME" => "enabled"` (B-1449: the legacy behaviour
     bound EVERY project, which is how three projects came to share one
     in-place-upgrade credential in their env files)

  Safe to run multiple times (upserts).
  """
  def setup_upgrade_token do
    setup_upgrade_token(System.get_env("UPGRADE_AUTH_TOKEN"))
  end

  def setup_upgrade_token(nil), do: IO.puts("ERROR: token argument is nil")
  def setup_upgrade_token(""), do: IO.puts("ERROR: token argument is empty")

  def setup_upgrade_token(token) when is_binary(token) do
    IO.puts("Storing upgrade auth token as secret...")

    case Secret.set_secret(
           "system",
           "upgrade_auth_token",
           token,
           "Shared token for OpsCenter.Runtime hot code upgrade endpoint",
           authorize?: false
         ) do
      :ok -> IO.puts("  Secret stored: system/upgrade_auth_token")
      {:error, err} -> IO.puts("  ERROR storing secret: #{inspect(err)}")
    end

    # Get all project slugs from the database
    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        IO.puts("Creating container bindings for #{length(projects)} projects...")

        for project <- projects do
          if upgrade_opt_in?(project) do
            attrs = %{
              project_slug: project.slug,
              env_var_name: "UPGRADE_AUTH_TOKEN",
              secret_service: "system",
              secret_key: "upgrade_auth_token",
              description: "Hot code upgrade auth token"
            }

            case ContainerBinding.create_binding(attrs, authorize?: false) do
              {:ok, _} ->
                IO.puts("  Binding created: #{project.slug} -> UPGRADE_AUTH_TOKEN")

              {:error, err} ->
                # Most likely a unique constraint (binding already exists) — not fatal
                IO.puts("  Binding for #{project.slug}: #{inspect(err)} (may already exist)")
            end
          else
            IO.puts("  Skipping #{project.slug}: no OPS_CENTER_RUNTIME=enabled config (B-1449)")
          end
        end

      {:error, err} ->
        IO.puts("ERROR loading projects: #{inspect(err)}")
    end

    IO.puts("Done.")
  end

  @doc """
  B-024 data migration: flip sensitive ContainerBinding rows from
  via: :env_file to via: :bundle. Idempotent — safe to run on every deploy.

  Calls the Ash update action so SyncIntentAfterBinding fires and
  recomputes `desired_config_hash` for each affected project, which
  lets the reconciler detect the config-surface change and dispatch
  apply_config on next tick.

  Usage:
    bin/ops_center eval "OpsCenter.Release.migrate_bindings_to_bundle()"
  """
  def migrate_bindings_to_bundle do
    load_app()

    Ecto.Migrator.with_repo(OpsCenter.Repo, fn _repo ->
      sensitive = ~r/_KEY$|_SECRET$|_PASSWORD$|_TOKEN$|_SIGNING_|CLOAK|PRIVATE_KEY/i

      never =
        ~w(OPS_CENTER_URL VM_CALLBACK_URL RELEASE_COOKIE RELEASE_DISTRIBUTION
           RELEASE_NODE SERVER_NAME ARTIFACT_HASH CONFIG_HASH HEARTBEAT_TOKEN)

      case Ash.read(ContainerBinding, authorize?: false) do
        {:ok, all} ->
          candidates =
            Enum.filter(all, fn b ->
              b.via == :env_file and b.is_active and
                b.env_var_name not in never and
                Regex.match?(sensitive, b.env_var_name)
            end)

          IO.puts("migrate_bindings_to_bundle: #{length(candidates)} binding(s) to flip")

          Enum.each(candidates, fn b ->
            b
            |> Ash.Changeset.for_update(:update, %{via: :bundle}, authorize?: false)
            |> Ash.update(authorize?: false)
            |> case do
              {:ok, _} -> IO.puts("  ok [#{b.project_slug}] #{b.env_var_name}")
              {:error, e} -> IO.puts("  ERR [#{b.project_slug}] #{b.env_var_name}: #{inspect(e)}")
            end
          end)

          IO.puts("migrate_bindings_to_bundle: done")

        {:error, reason} ->
          IO.puts("migrate_bindings_to_bundle: ERROR reading bindings: #{inspect(reason)}")
      end
    end)
  end

  # build_agent secret surface (B-076 step 1). Each tuple is
  # `{env_var_read, secret_key, description}`. `service` is "build_agent"
  # for the whole set so the project's secrets live in one place and the
  # ContainerBindings (added in the follow-up step) reference one service.
  #
  # Values come from the Ansible vault that today renders
  # `build-agent.env.j2` on the static VM — importing them here makes the
  # reconciler-managed (generic) VM boot with the *same* cookie / tokens /
  # DB password, which is the precondition for the unpause (B-076/B-077).
  @build_agent_secrets [
    {"BUILD_AGENT_RELEASE_COOKIE", "release_cookie",
     "Erlang distribution cookie (fusebox mgmt cookie) — build_agent joins the fusebox cluster to RPC bakes"},
    {"BUILD_AGENT_DB_WRITER_PASSWORD", "db_writer_password",
     "Password for the scoped build_agent_writer Postgres role (direct artifact writes, B-022)"},
    {"BUILD_AGENT_HOST_DAEMON_TOKEN", "host_daemon_token",
     "Bearer token build_agent presents to the Fusebox host-daemon HTTP API"},
    {"BUILD_AGENT_INTERNAL_API_TOKEN", "internal_api_token",
     "Shared INTERNAL_API_TOKEN bearer — build-queue claim / done / failed + heartbeats"},
    {"BUILD_AGENT_DEPLOY_KEY", "deploy_key",
     "GitHub deploy key for cloning your-org/build_agent (and project repos) during builds"}
  ]

  @doc """
  B-076 step 1: import build_agent's secrets from the prod vault into the
  OpsCenter secret store (service: "build_agent"), so a reconciler-managed
  generic build_agent VM boots with the same cookie / tokens / DB password
  as the static VM.

  Reads each value from the environment (see `@build_agent_secrets`) and
  upserts a `Secret` row. A missing/empty env var for a given key is
  warned and skipped — so a partial run is safe and re-runnable.

  This intentionally does NOT create the ContainerBindings yet — that is
  the next step (it needs the DATABASE_URL / via:bundle wiring decisions
  in B-076). This call only lands the encrypted values.

  Usage (prod, against the running release):

      set -a; . /etc/app.env; set +a
      BUILD_AGENT_RELEASE_COOKIE=... \\
      BUILD_AGENT_DB_WRITER_PASSWORD=... \\
      BUILD_AGENT_HOST_DAEMON_TOKEN=... \\
      BUILD_AGENT_INTERNAL_API_TOKEN=... \\
      BUILD_AGENT_DEPLOY_KEY="$(cat key.pem)" \\
        /opt/app/bin/ops_center eval "OpsCenter.Release.setup_build_agent_secrets()"

  Safe to run multiple times (upserts).
  """
  def setup_build_agent_secrets do
    IO.puts("Importing build_agent secrets into service \"build_agent\"...")

    {stored, skipped} =
      Enum.reduce(@build_agent_secrets, {0, 0}, fn {env_var, key, desc}, {ok, skip} ->
        case System.get_env(env_var) do
          value when is_binary(value) and value != "" ->
            case Secret.set_secret("build_agent", key, value, desc, authorize?: false) do
              :ok ->
                IO.puts("  stored: build_agent/#{key} (from #{env_var})")
                {ok + 1, skip}

              {:error, err} ->
                IO.puts("  ERROR storing build_agent/#{key}: #{inspect(err)}")
                {ok, skip + 1}
            end

          _ ->
            IO.puts("  skipped: build_agent/#{key} — #{env_var} not set")
            {ok, skip + 1}
        end
      end)

    IO.puts("Done. #{stored} stored, #{skipped} skipped.")
  end

  # build_agent's non-secret env (Project.config, merged by EnvBuilder.config_map).
  # Mirrors the non-secret half of the Ansible build-agent.env.j2. Secrets
  # (cookie/db/tokens) come via the :bundle bindings below, not here.
  @build_agent_config %{
    "MIX_ENV" => "prod",
    "PATH" => "/root/.asdf/shims:/root/.asdf/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "ASDF_DIR" => "/root/.asdf",
    "HEX_HOME" => "/build/.hex",
    "MIX_HOME" => "/build/.mix",
    "BUILD_ERLANG_VERSION" => "28.5.0.8",
    "BUILD_ELIXIR_VERSION" => "1.20.5-otp-28",
    "BUILD_NODEJS_VERSION" => "22.23.2",
    "RELEASE_DISTRIBUTION" => "name"
  }
  # Host-daemon addresses come from the default server in OpsCenter.Topology.
  @doc false
  def build_agent_config(server \\ OpsCenter.Topology.default_server()) do
    Map.merge(@build_agent_config, %{
      "HOST_DAEMON_URL" => "http://#{OpsCenter.Topology.fc_bridge_ip(server)}:9090",
      "FUSEBOX_DEFAULT_NODE" => to_string(OpsCenter.Topology.fusebox_node(server))
    })
  end

  @build_agent_resource_spec %{
    memory_mb: 12_288,
    cpu_units: 4,
    disk_size_mb: 8192,
    # B-188 (build-agent-zfs-native): the build cache is a ZFS zvol, not the
    # loose build_agent_cache.ext4 file. Fusebox attaches this device as the
    # sidecar /dev/vdb (snapshot/send-able, no loop-mount corruption footgun).
    # The zvol is created/sized by roles/zfs; see infrastructure/host_vars.
    sidecar_path: "/dev/zvol/rpool/build/cache"
  }

  @doc false
  def build_agent_resource_spec, do: @build_agent_resource_spec

  # ContainerBindings for build_agent's secrets, all via :bundle (sealed into the
  # VmBootToken, never on disk). Each tuple is `{env_var, secret_key}`; the
  # service is "build_agent" (imported by setup_build_agent_secrets/0).
  #   RELEASE_COOKIE — OpsCenter.Runtime set_cookie's it pre-cluster (off-disk OK).
  #   DB_PASSWORD    — feeds the build_agent_writer@ops_center DATABASE_URL
  #                    (EnvBuilder.maybe_put_database_url build_agent clause).
  #   HOST_DAEMON_TOKEN / CALLBACK_TOKEN — Fusebox host-daemon + OpsCenter callbacks.
  # INTERNAL_API_TOKEN / HEARTBEAT_TOKEN come from EnvBuilder.heartbeat_map (fleet-wide).
  @build_agent_bindings [
    {"RELEASE_COOKIE", "release_cookie"},
    {"DB_PASSWORD", "db_writer_password"},
    {"HOST_DAEMON_TOKEN", "host_daemon_token"},
    {"CALLBACK_TOKEN", "internal_api_token"}
  ]

  @doc """
  B-076 step 1 (cont.): wire build_agent's env surface so a reconciler-managed
  generic VM boots equivalent to the static VM.

  1. Sets `Project.config` (non-secret toolchain/config env) on the build_agent
     project — EnvBuilder merges it as a low-precedence base.
  2. Creates the `:bundle` ContainerBindings mapping the imported
     `build_agent/*` secrets to their env vars.

  Requires `setup_build_agent_secrets/0` to have run first (the secrets must
  exist). Idempotent — re-running updates config and skips existing bindings.

  Usage (prod): bin/ops_center rpc "OpsCenter.Release.setup_build_agent_bindings()"
  """
  def setup_build_agent_bindings do
    load_app()

    case Project.by_slug("build_agent", authorize?: false, not_found_error?: false) do
      {:ok, nil} ->
        IO.puts("ERROR: no build_agent Project row")

      {:ok, project} ->
        IO.puts("Setting build_agent Project.config + VM resource spec...")

        case project
             |> Ash.Changeset.for_update(
               :update,
               Map.merge(%{config: build_agent_config()}, @build_agent_resource_spec),
               authorize?: false
             )
             |> Ash.update() do
          {:ok, _} -> IO.puts("  config/resource spec set")
          {:error, e} -> IO.puts("  ERROR setting config/resource spec: #{inspect(e)}")
        end

        IO.puts("Creating build_agent :bundle bindings...")

        for {env_var, secret_key} <- @build_agent_bindings do
          attrs = %{
            project_slug: "build_agent",
            env_var_name: env_var,
            secret_service: "build_agent",
            secret_key: secret_key,
            via: :bundle,
            description: "build_agent #{env_var} (B-076)"
          }

          case ContainerBinding.create_binding(attrs, authorize?: false) do
            {:ok, _} -> IO.puts("  bound #{env_var} <- build_agent/#{secret_key} (:bundle)")
            {:error, err} -> IO.puts("  #{env_var}: #{inspect(err)} (may already exist)")
          end
        end

        IO.puts("Done.")

      {:error, err} ->
        IO.puts("ERROR loading build_agent project: #{inspect(err)}")
    end
  end

  @doc """
  B-468: provision write-enabled deploy keys + `main` branch protection for the
  the coding-agent service coder across its five target repos (ops_center, fusebox,
  build_agent, ops_center_runtime, example_app).

  Registers a write deploy key per repo, stores each private key as
  `coding_agent/deploy_key_<slug>`, binds it as `AGENT_DEPLOY_KEY_<SLUG>`
  (`:env_file` — the coding-agent service has no ops_center_runtime to consume a sealed bundle) on
  the coding-agent project if it exists (else deferred — run
  `ensure_agent_bindings()` after B-022 creates the project), and protects
  `main` so the non-admin deploy key cannot push it (a repo admin still can —
  `enforce_admins: false`). Idempotent — re-running keeps existing keys/secrets.

  Requires a GitHub OAuth token in the secret store (service "github").

  Usage (prod):
    bin/ops_center rpc "OpsCenter.Release.provision_agent_write_keys()"

  Pass `branch_protection: false` to register keys only (no protection change),
  or `protection_opts: [...]` to tune the policy — see
  `GitHubClient.set_branch_protection/4`.
  """
  def provision_agent_write_keys(opts \\ []) do
    load_app()
    Application.ensure_all_started(:req)

    case GitHubProvisioner.provision_agent_write_access(opts) do
      {:ok, results} ->
        IO.puts("the coding-agent service write-access provisioning (B-468):")

        for {slug, r} <- Enum.sort_by(results, &elem(&1, 0)) do
          IO.puts("  #{slug} (#{r.owner_repo}):")
          IO.puts("    deploy_key:        #{inspect(r.deploy_key)}")
          IO.puts("    secret:            #{inspect(r.secret)}")
          IO.puts("    binding:           #{inspect(r.binding)}")
          IO.puts("    branch_protection: #{inspect(r.branch_protection)}")
        end

        IO.puts("Done.")

      {:error, :github_token_missing} ->
        IO.puts("ERROR: no GitHub OAuth token in the secret store (service \"github\").")

        # (the old `{:error, err}` catch-all was unreachable: the case above
        # enumerates every error the provision step can return — Elixir 1.20's
        # type system flags it)
    end
  end

  @doc """
  B-468/B-022: (re)create the coding-agent `AGENT_DEPLOY_KEY_<SLUG>` `:env_file`
  bindings from the already-stored `coding_agent/deploy_key_<slug>` secrets.
  Run after the coding-agent project row exists.

  Usage: bin/ops_center rpc "OpsCenter.Release.ensure_agent_bindings()"
  """
  def ensure_agent_bindings(agent_slug \\ GitHubProvisioner.agent_project_slug()) do
    load_app()

    case GitHubProvisioner.ensure_agent_bindings(agent_slug) do
      {:ok, results} ->
        for {slug, r} <- Enum.sort_by(results, &elem(&1, 0)) do
          IO.puts("  AGENT_DEPLOY_KEY_#{String.upcase(slug)}: #{inspect(r)}")
        end

        IO.puts("Done.")

      {:error, {:no_project, slug}} ->
        IO.puts("ERROR: no #{slug} Project row yet (create it in B-022 first).")
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  @doc """
  B-3077: re-encrypt every vault ciphertext under the current default key
  (step 3 of the Cloak key rotation, runbook `secret-rotation.md`). Dry run by
  default; it prints counts per tag and never prints values.

      bin/ops_center rpc "OpsCenter.Release.reencrypt_vault()"
      bin/ops_center rpc "OpsCenter.Release.reencrypt_vault(dry_run: false)"
  """
  def reencrypt_vault(opts \\ []) do
    report = OpsCenter.Vault.Reencrypt.run(opts)
    IO.puts(inspect(report, pretty: true))
    report
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end

  @doc """
  Seeds the GITHUB_TOKEN for private dependency access during builds.

  Usage:
    bin/ops_center eval "OpsCenter.Release.setup_build_token()"

  This reads GITHUB_TOKEN from the environment and:
  1. Stores it as a secret (service: "github", key: "private_dep_token")
  2. Creates a GITHUB_TOKEN container binding for each project

  The build agent writes a /root/.netrc from this token so git
  authenticates HTTPS fetches to github.com for private dependencies.
  Safe to run multiple times (upserts).
  """
  def setup_build_token do
    setup_build_token(System.get_env("GITHUB_TOKEN"))
  end

  def setup_build_token(nil), do: IO.puts("ERROR: GITHUB_TOKEN is nil")
  def setup_build_token(""), do: IO.puts("ERROR: GITHUB_TOKEN is empty")

  def setup_build_token(token) when is_binary(token) do
    IO.puts("Storing GitHub private dep token as secret...")

    case Secret.set_secret(
           "github",
           "private_dep_token",
           token,
           "GitHub token for private dependency access during builds",
           authorize?: false
         ) do
      :ok -> IO.puts("  Secret stored: github/private_dep_token")
      {:error, err} -> IO.puts("  ERROR storing secret: #{inspect(err)}")
    end

    case Ash.read(Project, authorize?: false) do
      {:ok, projects} ->
        IO.puts("Creating GITHUB_TOKEN bindings for #{length(projects)} projects...")

        for project <- projects do
          attrs = %{
            project_slug: project.slug,
            env_var_name: "GITHUB_TOKEN",
            secret_service: "github",
            secret_key: "private_dep_token",
            description: "GitHub token for private dependency access during builds"
          }

          case ContainerBinding.create_binding(attrs, authorize?: false) do
            {:ok, _} ->
              IO.puts("  Binding created: #{project.slug} -> GITHUB_TOKEN")

            {:error, err} ->
              IO.puts("  Binding for #{project.slug}: #{inspect(err)} (may already exist)")
          end
        end

      {:error, err} ->
        IO.puts("ERROR loading projects: #{inspect(err)}")
    end

    IO.puts("Done.")
  end

  # ── B-825: seed the ManagedService registry ────────────────────────────────

  # The fleet's non-Project inventory, MEASURED on 2026-07-30 rather than
  # assumed: `systemctl is-active` for each unit on each host. Getting this
  # wrong is not a cosmetic problem — a row that names a unit a host does not
  # run makes the registry cry wolf on day one, and an always-red signal is how
  # you teach people to skim past the day it matters.
  #
  # Verified active on ALL FOUR Firecracker hosts: meilisearch, falco-modern-bpf,
  # haproxy, fusebox, pgbouncer, victorialogs, pg-replica-proxy.
  # patroni: the compute hosts (compute) + the db voter (db_voter) only.
  #
  # `meilisearch` and `falco-modern-bpf` are the point of the exercise: both run
  # on every Firecracker host and were watched on NONE of them, because the old
  # list was a hardcoded attribute in fusebox that nobody had edited since B-698.
  # Which hosts each declaration applies to is DEPLOYMENT data, not code: the
  # `hosts:` field below is a selector resolved at seed time against
  # `config :ops_center, :fleet_seed` (host classes plus a few role lists).
  # With no fleet configured, host-scoped declarations are skipped rather than
  # seeded with `hosts: []`, which would mean "every host".
  #
  #   * `{:classes, [class]}` — every host of those inventory classes
  #   * `{:role, key}` — the host list under that key (e.g. `:backup_hosts`)
  #   * `:meili` — compute + build hosts minus `:meili_disabled_hosts`
  #   * `:epmd` — build hosts + `:build_server_hosts` + db voters

  # B-836: base-OS furniture. Default-deny for units means every running service
  # must be accounted for, and ~19 of the ~27 on each host are distro plumbing
  # nobody would ever want to manage.
  #
  # These are declared, not filtered, and that is the point. The alternative —
  # having fusebox report only "interesting" units — moves the fleet's notion of
  # furniture back into daemon source, which is the mistake B-824 exists to
  # correct: changing it would need a fleet-wide deploy, and an operator could
  # not see WHY something was or was not reported. Here it is a row, with an
  # owner and a reason, exactly as B-826 requires of any silencing.
  #
  # Measured on all four Firecracker hosts on 2026-07-30, and on the db voter again
  # on 2026-08-01 once it began reporting its full running set (B-867) — so this
  # is the fleet as it actually is rather than a guess at a Debian base.
  #
  # the db voter contributed atd, multipathd, qemu-guest-agent and serial-getty@:
  # a db_voter is a plain VM rather than a Firecracker host, so it carries guest
  # and console furniture the compute boxes do not.
  #
  # `@` names are systemd TEMPLATES: `user@.service` covers `user@0`,
  # `user@1000`, and any future instance, because systemd reports the template's
  # FragmentPath for every instance.
  # BUS-ACTIVATED units are furniture that only sometimes exists. Unlike
  # everything else here they are not running at seed time, so they cannot be
  # found by snapshotting `systemctl` once — they start on demand (an
  # `unattended-upgrades` check, an Ansible `hostnamectl`), live for a minute,
  # and exit. To `UndeclaredUnit` each appearance is a new undeclared service, so
  # they do not sit red, they FLAP: `packagekit.service` raised and resolved on
  # all four hosts roughly every five minutes from the moment B-836 shipped.
  #
  # That is the exact failure this file's own header warns about — an always-red
  # signal teaches people to skim past the day it matters — arriving as chatter
  # rather than as a stuck alert. Identified by carrying a `BusName`
  # (`systemctl show -p BusName`), measured on two hosts 2026-07-31 rather
  # than guessed; hostnamed/localed have not fired yet and are declared because
  # they are the same mechanism and will.
  @bus_activated_units ~w(
    packagekit.service
    systemd-hostnamed.service
    systemd-localed.service
    systemd-timedated.service
  )

  @base_os_units ~w(
    atd.service
    chrony.service
    cron.service
    dbus.service
    fail2ban.service
    getty@.service
    multipathd.service
    netavark-firewalld-reload.service
    networkd-dispatcher.service
    podman.service
    polkit.service
    qemu-guest-agent.service
    rsyslog.service
    serial-getty@.service
    ssh.service
    systemd-journald.service
    systemd-logind.service
    systemd-networkd.service
    systemd-resolved.service
    systemd-udevd.service
    unattended-upgrades.service
    user@.service
  ) ++ @bus_activated_units

  @managed_services [
    %{
      name: "haproxy.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :high,
      recovery:
        "systemctl reset-failed haproxy && systemctl start haproxy. Validate config " <>
          "independently first: haproxy -c -f /etc/haproxy/haproxy.cfg. See " <>
          "runbooks/control-plane-unit-failed.md — a 226/NAMESPACE transient used to " <>
          "become permanent via the start limit (B-698)."
    },
    %{
      name: "fusebox.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :high,
      recovery: "systemctl restart fusebox. VMs are re-adopted on start and survive the restart."
    },
    %{
      name: "pgbouncer.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :high,
      # B-3220: a connection-slot wedge is fixed by a restart, but only ONE
      # host at a time (the dispatcher's fleet lease) and never beyond 2/h.
      agent_restartable: true,
      restart_mode: :restart,
      max_restarts_per_hour: 2,
      recovery: "systemctl restart pgbouncer; ansible role `pgbouncer` to reconcile config."
    },
    %{
      name: "meilisearch.service",
      kind: :host_unit,
      hosts: :meili,
      criticality: :high,
      # B-3220: an indexing stall / task backlog needs a full stop-then-start,
      # not an in-place restart. The row's recovery note names the disk-pressure
      # check a human must make before approving.
      agent_restartable: true,
      restart_mode: :stop_start,
      max_restarts_per_hour: 1,
      recovery:
        "systemctl restart meilisearch; ansible role `meilisearch`. Check host_facts.meili for disk/snapshot pressure first — a full meili mount is the usual cause."
    },
    %{
      name: "victorialogs.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :normal,
      recovery:
        "systemctl restart victorialogs; ansible role `victorialogs`. The log STORE (:9429, basic auth, B-3079): while down, nothing is stored and every log read fails — diagnose from journalctl on the host."
    },
    %{
      name: "victorialogs-insert.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :normal,
      recovery:
        "systemctl restart victorialogs-insert; ansible role `victorialogs`. The insert-only frontend on :9428 (B-3079) every guest and fusebox ships to: while down, VM and app logs are not collected."
    },
    %{
      name: "pg-replica-proxy.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute build_hosts)},
      criticality: :normal,
      recovery:
        "systemctl restart pg-replica-proxy; ansible. Note B-698: an orphaned instance holding :6433 can make DB probes pass while :443 is gone."
    },
    %{
      name: "falco-modern-bpf.service",
      kind: :host_unit,
      # B-867: the db voter too. It genuinely runs there and should — dropping
      # security monitoring on the host that holds a raft vote and every offsite
      # backup would be the wrong asymmetry. It was absent only because this list
      # predates the db voter being modelled at all.
      hosts: {:classes, ~w(compute build_hosts db_voters)},
      criticality: :normal,
      recovery:
        "systemctl restart falco-modern-bpf; ansible role `falco`. FalcoSilent already covers event-flow silence; this row covers the unit itself."
    },

    # --- host units, compute + db_voter --------------------------------------
    %{
      name: "patroni.service",
      kind: :host_unit,
      hosts: {:classes, ~w(compute db_voters)},
      criticality: :high,
      recovery:
        "Do NOT blind-restart. Check `patronictl -c /etc/patroni/patroni.yml list` on a " <>
          "surviving node first — see runbooks/host-services.md. A restart on the leader " <>
          "triggers a failover."
    },

    # --- timers (declared now, EVALUATED later — see B-828/Tier 2) -----------
    %{
      name: "db-backup",
      kind: :timer,
      hosts: {:role, :backup_hosts},
      criticality: :high,
      liveness: %{"max_success_age_seconds" => 129_600},
      recovery:
        "systemctl start db-backup on the backup host; confirm `Dump complete: N succeeded, 0 failed`. " <>
          "Backup staleness is already alerted per-database by BackupStale (B-821) — this row " <>
          "exists so the timer itself is declared, and is not evaluated until :timer observation lands."
    },
    %{
      name: "zfs-replicate",
      kind: :timer,
      hosts: {:role, :zfs_replicate_hosts},
      criticality: :normal,
      liveness: %{"max_success_age_seconds" => 86_400},
      recovery:
        "systemctl start zfs-replicate on the replication host; it snapshots rpool/postgres and " <>
          "sends to cold/backups/postgres (the OTHER physical disk). A failure is " <>
          "usually the preflight refusing: the script re-checks every run that PG's " <>
          "datadir and pg_wal are in one dataset with no extra tablespaces, and " <>
          "REFUSES rather than take a snapshot that only looks like a backup. Do not " <>
          "work around that — it means the snapshot would not be atomic. Restore " <>
          "procedure: runbooks/database-backups.md. Declare it only on hosts with a " <>
          "second physical disk: a copy on the same disk is not a backup (B-852)."
    },

    # --- external (decision D2) ----------------------------------------------
    #
    # The OFFSITE end, which B-821 cannot see: it reports whether each dump
    # succeeded, not whether a recent archive exists at Tarsnap. A dump that
    # succeeds locally and then fails to upload leaves B-821 green with nothing
    # recoverable. `BackupArchiveStale` reads this row to learn which hosts are
    # expected to hold archives — adding a second backup host is a seed change,
    # not a code change.
    %{
      name: "tarsnap-archives",
      kind: :external,
      hosts: {:role, :backup_hosts},
      criticality: :high,
      liveness: %{
        "probe" => "tarsnap_archive_age",
        "max_archive_age_seconds" => 129_600,
        "note" =>
          "newest archive age, scanned hourly on the host by tarsnap-archive-scan " <>
            "and shipped as a cached host fact — never probed from a rule"
      },
      recovery:
        "On the backup host: systemctl start db-backup (the uploader), then " <>
          "systemctl start tarsnap-archive-scan to refresh the fact. List directly with " <>
          "tarsnap --keyfile /etc/tarsnap/tarsnap.key --cachedir /var/cache/tarsnap " <>
          "--list-archives -v | sort -k2 | tail. See runbooks/backup-archive-stale.md."
    },

    # --- known-and-unmanaged (B-836 default-deny for units) ------------------
    #
    # `epmd.service` runs wherever apt Erlang is installed: the build hosts,
    # the build-server host (the build server by role even though its class is `compute`), and
    # the db voter via the Patroni/backup tooling layer. That asymmetry was invisible
    # until default-deny for units, and it is exactly the "why is this here?"
    # the rule exists to raise.
    #
    # Resolved rather than merely silenced: `erlang-base` (1:27.3.4.6) is
    # installed from apt on the build hosts because the build role needs a
    # system Erlang toolchain, and Debian's packaging ships epmd as a
    # socket-activated unit. a compute host has no apt Erlang — fusebox is a release
    # with bundled ERTS — hence the split. It is deliberate, a consequence of the
    # host class/role, and not load-bearing for anything we run: every BEAM here
    # talks to its own epmd. Left running rather than masked, because masking it
    # is a change with a cost and no benefit.
    %{
      name: "epmd.service",
      kind: :ignored,
      # B-3216: the build-server host was missing here because the old list used only
      # @build_hosts ++ ["the db voter"]. It is the `build_server` role host in the
      # inventory and has apt Erlang, so UndeclaredUnit kept raising it there.
      hosts: :epmd,
      criticality: :low,
      owner: "platform",
      liveness: %{
        "reason" =>
          "Debian erlang-base packaging on the build hosts and the build-server " <>
            "role host; socket-activated, not load-bearing (each BEAM runs its " <>
            "own epmd). Absent on hosts that run only release-bundled ERTS."
      },
      recovery: "None needed — apt owns this unit. Removing it means removing erlang-base."
    },
    # B-1958: the Meili page-cache prewarm. A transient `systemd-run` unit that
    # fusebox starts right after each clone-adopt and that exits on its own in
    # seconds to a minute (bounded by RuntimeMaxSec=1800). Every roll would
    # otherwise raise and resolve an UndeclaredUnit finding (2026-10-12, the build-server host).
    %{
      name: "meili-prewarm.service",
      kind: :ignored,
      hosts: :meili,
      criticality: :low,
      owner: "platform",
      liveness: %{
        "reason" =>
          "B-1958 transient prewarm after each Meili clone-adopt; started by fusebox " <>
            "(Fusebox.MeiliWarm) via an exact-argv sudoers grant, exits on its own. " <>
            "Its outcome is /var/lib/meili-warm/status.json, read by the activation controller."
      },
      recovery:
        "None needed. A stuck run is capped by RuntimeMaxSec; the controller returns the host after warm_max_ms anyway."
    }
  ]

  # `:ignored` rows for the base-OS units, with `hosts: []` (anywhere). Built
  # rather than hand-written so the list above stays readable as ONE decision
  # with one rationale, instead of eighteen near-identical literals.
  @base_os_services (for unit <- @base_os_units do
                       %{
                         name: unit,
                         kind: :ignored,
                         hosts: [],
                         criticality: :low,
                         owner: "platform",
                         liveness: %{
                           "reason" =>
                             if unit in @bus_activated_units do
                               "base-OS furniture, BUS-ACTIVATED — distro-packaged, started on " <>
                                 "demand by dbus and gone again in about a minute, so it is " <>
                                 "undeclared-and-running only intermittently. Ignored because " <>
                                 "every appearance would otherwise raise and resolve a fresh " <>
                                 "finding (B-860); managed by apt and not by us"
                             else
                               "base-OS furniture — distro-packaged, present on every host, " <>
                                 "managed by apt and not by us (B-836)"
                             end
                         },
                         recovery: "None. If this is failing, it is an OS problem, not a fleet one."
                       }
                     end)

  defp fleet_seed, do: Application.get_env(:ops_center, :fleet_seed, %{})

  defp class_hosts(classes) do
    host_classes = Map.get(fleet_seed(), :host_classes, %{})
    Enum.flat_map(classes, &Map.get(host_classes, &1, []))
  end

  defp role_hosts(key), do: Map.get(fleet_seed(), key, [])

  defp resolve_hosts({:classes, classes}), do: class_hosts(classes)
  defp resolve_hosts({:role, key}), do: role_hosts(key)

  defp resolve_hosts(:meili), do: class_hosts(~w(compute build_hosts)) -- role_hosts(:meili_disabled_hosts)

  defp resolve_hosts(:epmd),
    do: Enum.uniq(class_hosts(~w(build_hosts)) ++ role_hosts(:build_server_hosts) ++ class_hosts(~w(db_voters)))

  # Host-scoped declarations resolved against the configured fleet; a
  # declaration whose selector names no host is skipped (an empty `hosts`
  # list would mean "every host").
  defp managed_services do
    Enum.flat_map(@managed_services, fn decl ->
      case resolve_hosts(decl.hosts) do
        [] -> []
        hosts -> [%{decl | hosts: hosts}]
      end
    end)
  end

  @doc """
  Seed the ManagedService registry (B-825).

  Idempotent — every row upserts by name, so this is safe to re-run and is the
  reproducible way to change the fleet's declared inventory. This runs
  automatically at the end of `migrate/0` (B-3215), so a declaration in code
  reaches prod with the deploy that carries it. The `eval` form below is a
  fallback for re-seeding a running node without a full deploy:

      bin/ops_center eval "OpsCenter.Release.seed_managed_services()"

  Does NOT delete rows that are no longer listed here. Retiring a service is a
  deliberate act: set `enabled: false` on the row rather than dropping it, so the
  recovery note and the fact we ever ran the thing survive.

  `eval` runs in a fresh BEAM with the application loaded but NOT started, so the
  Repo has to be started explicitly — `load_app/0` alone leaves Ash raising
  "could not lookup Ecto repo OpsCenter.Repo because it was not started". Found
  the first time this was run for real, having only ever been exercised in tests
  where the Repo is already up. `with_repo/2` is the same mechanism `migrate/0`
  uses, and makes the documented invocation actually work.
  """
  def seed_managed_services do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(OpsCenter.Repo, fn _repo -> do_seed_managed_services() end)

    result
  end

  # B-916: services whose unit was renamed or removed. PARKED, not deleted — the
  # recovery note and the fact that we ever ran them is worth keeping, exactly as
  # `@decommissioned_servers` keeps a retired host.
  #
  # This needs its own step rather than riding the seed: `enabled` is deliberately
  # NOT in `upsert_by_name`'s `upsert_fields`, so re-seeding cannot flip it — and
  # that is correct, because an operator parking a still-declared row by hand
  # must not be clobbered by the next seed run. Dropping the name out of
  # `@managed_services` is therefore NOT sufficient on its own: the row simply
  # stops being refreshed and keeps alerting forever.
  # Operators list retired units here (config :ops_center,
  # :retired_managed_services, [%{name:, retired_on:, superseded_by:}]).
  defp retired_services, do: Application.get_env(:ops_center, :retired_managed_services, [])

  defp do_seed_managed_services do
    # Read the pre-seed names once so the deploy log can show WHAT changed.
    # Per-row chatter used to drown the signal; a single added/updated line
    # makes a deploy that declares a new unit visible in the release record.
    existing =
      case ManagedService.list(authorize?: false) do
        {:ok, services} ->
          MapSet.new(services, & &1.name)

        {:error, err} ->
          IO.puts("  ERROR reading ManagedService registry: #{inspect(err)}")
          MapSet.new()
      end

    {added, updated, failed} =
      Enum.reduce(managed_services() ++ @base_os_services, {0, 0, 0}, fn attrs, {a, u, f} ->
        case ManagedService.upsert_by_name(attrs, authorize?: false) do
          {:ok, _svc} ->
            if MapSet.member?(existing, attrs.name) do
              {a, u + 1, f}
            else
              {a + 1, u, f}
            end

          {:error, err} ->
            IO.puts("  ERROR declaring #{attrs.name}: #{inspect(err)}")
            {a, u, f + 1}
        end
      end)

    {retired, retired_skipped} =
      Enum.reduce(retired_services(), {0, 0}, fn decl, {r, s} ->
        case retire_managed_service(decl) do
          :ok -> {r + 1, s}
          :skip -> {r, s + 1}
        end
      end)

    IO.puts("ManagedService seed: #{added} added, #{updated} updated, #{failed} failed")
    IO.puts("Retired services parked: #{retired} updated, #{retired_skipped} absent")
    if failed > 0, do: {:error, failed}, else: :ok
  end

  # Park one retired service. Idempotent: an already-parked or absent row is a
  # skip, not an error, so the seed stays re-runnable.
  defp retire_managed_service(%{name: name} = decl) do
    # `list/0` + an Elixir filter rather than an Ash.Query: the registry is a few
    # dozen rows, and there is no `by_name` code interface to reach for.
    [authorize?: false]
    |> ManagedService.list()
    |> case do
      {:ok, services} -> Enum.filter(services, &(&1.name == name))
      _ -> []
    end
    |> case do
      [] ->
        :skip

      [%{enabled: false} | _] ->
        :skip

      [svc | _] ->
        note =
          "RETIRED #{decl.retired_on}: superseded by #{decl.superseded_by} (B-916). " <>
            "Kept for history; re-enable only if the old unit genuinely returns."

        case ManagedService.update(svc, %{enabled: false, recovery: note}, authorize?: false) do
          {:ok, _} ->
            IO.puts("  parked: #{name} -> #{decl.superseded_by}")
            :ok

          {:error, err} ->
            IO.puts("  ERROR parking #{name}: #{inspect(err)}")
            :skip
        end
    end
  end

  # B-822 item 1 / B-866: the fleet's host CLASSES, mirroring what
  # `inventories/production/group_vars/{compute,build_hosts,db_voters}.yml`
  # already declares to Ansible.
  #
  # Class is DECLARED INTENT, not observed reality, so §1.4 ("reality reports
  # itself") does not apply to it — a host does not discover that it is a
  # db_voter, an operator decides it. Under §1.1 that makes the control-plane DB
  # its home, seeded from code with a reason, exactly as B-825 does for
  # `@managed_services`. It duplicates the Ansible group_vars in the same way and
  # for the same reason: two consumers, one intent.
  #
  # Why this needs a seed at all, rather than arriving with the facts: the
  # host-facts ingest writes `metadata` ONLY through `register_server/2`, which
  # is reached only when the row does not yet exist. the db voter was newly
  # registered by the B-822 reporter and so carries its class; the build-server host and
  # a compute host predate that path entirely, so their rows have sat at `metadata: {}`
  # with no mechanism that could ever fill them. fusebox's pump does not send a
  # `server` block at all, so nothing was going to.
  #
  # Leaving them empty is not cosmetic. With class absent, code that needs "can
  # this host hold an artifact?" has nothing to ask, so it reaches for
  # `status != :offline` — which is what stalled ArtifactGc against the db voter for
  # 2.7 days (B-866). A half-populated model is worse than none: it looks
  # queryable and silently is not.
  # Per-host class/capabilities come from `config :ops_center, :fleet_seed`
  # (`:servers`, a list of %{name, host_type, class, capabilities}).
  defp server_classes, do: Map.get(fleet_seed(), :servers, [])

  # B-822 item 2. Decommissioned 2026-06-17 (B-168), and carrying
  # `last_seen_at: 2026-04-01`. (The dead service-catalogue blobs they also held
  # are stripped by the B-867 migration, which owns that one-shot data change.)
  #
  # MARKED, NOT DELETED, for the same reason `retired_services/0` parks a service
  # with `enabled: false` rather than dropping the row: the fact that we
  # ever ran these hosts, and when they stopped, is worth keeping. What is not
  # worth keeping is a dead service catalogue that reads like live inventory
  # during an incident.
  #
  # `status` is deliberately untouched. It is already `:offline`, which is what
  # every consumer filters on (and what keeps them out of ArtifactGc — B-866).
  # Retired hosts, from `:fleet_seed` `:decommissioned_servers`
  # (%{name, decommissioned_on}).
  defp decommissioned_servers, do: Map.get(fleet_seed(), :decommissioned_servers, [])

  @doc """
  Seed host `class` / `capabilities` onto every live `servers` row (B-822).

  Idempotent; merges into existing `metadata` rather than replacing it, so a
  key some other writer owns is not clobbered. Run in production with:

      bin/ops_center eval "OpsCenter.Release.seed_server_classes()"

  Does NOT create rows — a host that has never reported is a real absence and
  should be investigated, not conjured (the same rule `get_or_register_server/2`
  enforces on the ingest side).
  """
  def seed_server_classes do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(OpsCenter.Repo, fn _repo -> do_seed_server_classes() end)

    result
  end

  @doc """
  The seed itself, without `load_app/0` + `with_repo/2`. Public so tests can
  drive it against the sandbox Repo, same seam as `do_seed_managed_services/0`.
  """
  def do_seed_server_classes do
    {ok, skipped} =
      Enum.reduce(server_classes(), {0, 0}, fn decl, {ok, skipped} ->
        case apply_server_class(decl) do
          :ok -> {ok + 1, skipped}
          :skip -> {ok, skipped + 1}
        end
      end)

    {retired, retired_skipped} =
      Enum.reduce(decommissioned_servers(), {0, 0}, fn decl, {r, s} ->
        case retire_server(decl) do
          :ok -> {r + 1, s}
          :skip -> {r, s + 1}
        end
      end)

    IO.puts("Server class seed: #{ok} updated, #{skipped} absent")
    IO.puts("Decommissioned marked: #{retired} updated, #{retired_skipped} absent")
    :ok
  end

  # Mark a decommissioned host as such and strip the dead Consul service
  # Leaves `status` alone — it is already `:offline` and that is the field every
  # consumer filters on.
  defp retire_server(%{name: name} = decl) do
    case Server.by_name(name, authorize?: false) do
      {:ok, %{} = server} ->
        cleaned =
          (server.metadata || %{})
          |> Map.put("class", "decommissioned")
          |> Map.put("capabilities", [])
          |> Map.put("decommissioned_on", decl.decommissioned_on)

        case Server.update(server, %{metadata: cleaned}, authorize?: false) do
          {:ok, _} ->
            IO.puts("  #{name}: class=decommissioned on #{decl.decommissioned_on}")

            :ok

          {:error, err} ->
            IO.puts("  ERROR retiring #{name}: #{inspect(err)}")
            :skip
        end

      _ ->
        IO.puts("  #{name}: no servers row (already gone)")
        :skip
    end
  end

  defp apply_server_class(%{name: name} = decl) do
    case Server.by_name(name, authorize?: false) do
      {:ok, %{} = server} ->
        merged =
          (server.metadata || %{})
          |> Map.put("class", decl.class)
          |> Map.put("capabilities", decl.capabilities)

        case Server.update(server, %{metadata: merged, host_type: decl.host_type}, authorize?: false) do
          {:ok, _} ->
            IO.puts(
              "  #{name}: host_type=#{decl.host_type} class=#{decl.class} " <>
                "capabilities=#{Enum.join(decl.capabilities, ",")}"
            )

            :ok

          {:error, err} ->
            IO.puts("  ERROR updating #{name}: #{inspect(err)}")
            :skip
        end

      _ ->
        IO.puts("  #{name}: no servers row — not creating one")
        :skip
    end
  end

  # B-1449: same semantics as EnvBuilder.upgrade_opt_in?/1 — a project only
  # receives UPGRADE_AUTH_TOKEN when its config carries the runtime opt-in
  # ("OPS_CENTER_RUNTIME" => "enabled", B-4731).
  defp upgrade_opt_in?(project) do
    Map.get(project.config || %{}, "OPS_CENTER_RUNTIME") == "enabled"
  end
end
