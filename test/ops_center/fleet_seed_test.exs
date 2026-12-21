defmodule OpsCenter.FleetSeedTest do
  @moduledoc """
  B-2: an installation declares its fleet (`FLEET_SEED_JSON`) and the release
  seeds read it as `config :ops_center, :fleet_seed`.

  Before this, nothing in a release could set `:fleet_seed` (only tests did),
  so hand-registered servers kept `metadata: {}` forever and Patroni polled
  only the self-registered voter: no majority on a healthy cluster.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.FleetSeed
  alias OpsCenter.FleetSeedFixture

  # The fixture's fleet as an installation would write it in FLEET_SEED_JSON.
  defp fixture_json do
    Jason.encode!(%{
      "host_classes" => %{
        "compute" => ["compute-1", "compute-2"],
        "build_hosts" => ["build-1", "build-2"],
        "db_voters" => ["voter-1"]
      },
      "meili_disabled_hosts" => ["build-1"],
      "build_server_hosts" => ["compute-1"],
      "backup_hosts" => ["voter-1"],
      "zfs_replicate_hosts" => ["compute-2"],
      "servers" => [
        server("compute-1", "server", "compute", ~w(firecracker fusebox haproxy_serve meili_serve postgres)),
        server("compute-2", "server", "compute", ~w(firecracker fusebox haproxy_serve meili_serve postgres)),
        server("build-1", "server", "build_hosts", ~w(firecracker fusebox runner)),
        server("build-2", "server", "build_hosts", ~w(firecracker fusebox meili_build runner)),
        server("voter-1", "vm", "db_voters", ~w(postgres_voter tarsnap_backup))
      ],
      "decommissioned_servers" => [
        %{"name" => "old-1", "decommissioned_on" => "2026-06-17"},
        %{"name" => "old-2", "decommissioned_on" => "2026-06-17"}
      ]
    })
  end

  defp server(name, host_type, class, capabilities) do
    %{"name" => name, "host_type" => host_type, "class" => class, "capabilities" => capabilities}
  end

  describe "decode/1" do
    test "the fixture fleet round-trips from JSON into the shape the seeds read" do
      assert {:ok, seed} = FleetSeed.decode(fixture_json())
      assert seed == FleetSeedFixture.config()
    end

    test "no declaration means no seed (today's behaviour)" do
      assert FleetSeed.decode(nil) == {:ok, nil}
      assert FleetSeed.decode("") == {:ok, nil}
      assert FleetSeed.decode("   ") == {:ok, nil}
    end

    test "host_classes is derived from the servers' classes when not given" do
      json =
        Jason.encode!(%{
          "servers" => [
            server("server1", "server", "compute", ~w(fusebox postgres)),
            server("server2", "server", "compute", ~w(fusebox postgres)),
            server("server3", "vm", "db_voters", ~w(postgres_voter))
          ]
        })

      assert {:ok, seed} = FleetSeed.decode(json)

      assert seed.host_classes == %{
               "compute" => ["server1", "server2"],
               "db_voters" => ["server3"]
             }
    end

    test "host_type is whitelisted and becomes an atom; anything else is refused" do
      ok = Jason.encode!(%{"servers" => [server("server3", "vm", "db_voters", [])]})
      assert {:ok, %{servers: [%{host_type: :vm}]}} = FleetSeed.decode(ok)

      bad = Jason.encode!(%{"servers" => [server("server3", "container", "db_voters", [])]})
      assert {:error, message} = FleetSeed.decode(bad)
      assert message =~ "host_type"
      assert message =~ "server3"
    end

    test "an unknown top-level key is refused, so a typo cannot silently drop a role" do
      json = Jason.encode!(%{"servers" => [], "backup_host" => ["server3"]})

      assert {:error, message} = FleetSeed.decode(json)
      assert message =~ "backup_host"
    end

    test "a server without a name, or with non-string capabilities, is refused" do
      no_name = Jason.encode!(%{"servers" => [%{"host_type" => "server", "class" => "compute"}]})
      assert {:error, _} = FleetSeed.decode(no_name)

      bad_caps = Jason.encode!(%{"servers" => [server("server1", "server", "compute", [1, 2])]})
      assert {:error, message} = FleetSeed.decode(bad_caps)
      assert message =~ "capabilities"
    end

    test "a server listed twice is refused" do
      json =
        Jason.encode!(%{
          "servers" => [
            server("server1", "server", "compute", []),
            server("server1", "server", "compute", [])
          ]
        })

      assert {:error, message} = FleetSeed.decode(json)
      assert message =~ "server1"
    end

    test "invalid JSON is an error, not a crash" do
      assert {:error, message} = FleetSeed.decode("{not json")
      assert message =~ "FLEET_SEED_JSON"
    end
  end

  describe "decode!/1 (runtime.exs)" do
    test "returns the seed, or nil when nothing is declared" do
      assert FleetSeed.decode!(fixture_json()) == FleetSeedFixture.config()
      assert FleetSeed.decode!(nil) == nil
    end

    test "raises with the reason, so a bad declaration fails the boot loudly" do
      assert_raise ArgumentError, ~r/backup_host/, fn ->
        FleetSeed.decode!(Jason.encode!(%{"backup_host" => []}))
      end
    end
  end
end
