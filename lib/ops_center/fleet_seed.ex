defmodule OpsCenter.FleetSeed do
  @moduledoc """
  B-2: decode an installation's fleet declaration (`FLEET_SEED_JSON`) into
  `config :ops_center, :fleet_seed`, the map `OpsCenter.Release` seeds from.

  Before this, no release configuration could set `:fleet_seed` (only the
  tests did). Servers registered by hand kept `metadata: {}` for good, so
  capability checks answered "no" for them and `Patroni.endpoints/0` polled
  only the self-registered voter: no majority on a healthy cluster. The
  host-scoped managed-service declarations, which resolve hosts through the
  same map, were skipped too.

  The declaration is plaintext project config (Tier 3): an installation sets
  it with `set_config_key` and the reconciler applies it like any other key.

  Accepted JSON (every key optional; unknown keys are an error):

      {
        "servers": [
          {"name": "server1", "host_type": "server", "class": "compute",
           "capabilities": ["firecracker", "fusebox", "postgres"]}
        ],
        "host_classes": {"compute": ["server1"]},
        "backup_hosts": [], "zfs_replicate_hosts": [],
        "meili_disabled_hosts": [], "build_server_hosts": [],
        "decommissioned_servers": [{"name": "old-1", "decommissioned_on": "2026-06-17"}]
      }

  `host_classes` is derived from `servers[].class` when omitted.
  """

  # Role lists the seeds read through `role_hosts/1`. A fixed table: the
  # keys become atoms without String.to_atom/1 on input.
  @roles %{
    "backup_hosts" => :backup_hosts,
    "zfs_replicate_hosts" => :zfs_replicate_hosts,
    "meili_disabled_hosts" => :meili_disabled_hosts,
    "build_server_hosts" => :build_server_hosts
  }
  @known_keys ["servers", "host_classes", "decommissioned_servers" | Map.keys(@roles)]
  # Whitelisted: never String.to_atom/1 on configuration input.
  @host_types %{"server" => :server, "vm" => :vm}

  @type seed :: map()

  @doc """
  Decode and validate a declaration. `{:ok, nil}` when nothing is declared.
  """
  @spec decode(String.t() | nil) :: {:ok, seed() | nil} | {:error, String.t()}
  def decode(nil), do: {:ok, nil}

  def decode(json) when is_binary(json) do
    if String.trim(json) == "" do
      {:ok, nil}
    else
      case Jason.decode(json) do
        {:ok, %{} = map} -> build(map)
        {:ok, _other} -> {:error, "FLEET_SEED_JSON must be a JSON object"}
        {:error, _} -> {:error, "FLEET_SEED_JSON is not valid JSON"}
      end
    end
  end

  @doc """
  Like `decode/1`, raising `ArgumentError` with the reason: used by
  `config/runtime.exs`, so a bad declaration fails the boot loudly instead of
  seeding half a fleet.
  """
  @spec decode!(String.t() | nil) :: seed() | nil
  def decode!(json) do
    case decode(json) do
      {:ok, seed} -> seed
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp build(map) do
    with :ok <- known_keys(map),
         {:ok, servers} <- servers(Map.get(map, "servers", [])),
         {:ok, host_classes} <- host_classes(Map.get(map, "host_classes"), servers),
         {:ok, roles} <- roles(map),
         {:ok, decommissioned} <- decommissioned(Map.get(map, "decommissioned_servers")) do
      seed =
        roles
        |> Map.put(:servers, servers)
        |> Map.put(:host_classes, host_classes)

      {:ok, if(decommissioned, do: Map.put(seed, :decommissioned_servers, decommissioned), else: seed)}
    end
  end

  defp known_keys(map) do
    case Map.keys(map) -- @known_keys do
      [] -> :ok
      unknown -> {:error, "FLEET_SEED_JSON: unknown key(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp servers(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case server(entry) do
        {:ok, server} -> {:cont, {:ok, [server | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> unique_names(Enum.reverse(acc))
      error -> error
    end
  end

  defp servers(_), do: {:error, "FLEET_SEED_JSON: servers must be a list"}

  defp server(%{"name" => name} = entry) when is_binary(name) and name != "" do
    with {:ok, host_type} <- host_type(name, Map.get(entry, "host_type", "server")),
         {:ok, class} <- class(name, Map.get(entry, "class")),
         {:ok, capabilities} <- string_list(name, "capabilities", Map.get(entry, "capabilities", [])) do
      {:ok, %{name: name, host_type: host_type, class: class, capabilities: capabilities}}
    end
  end

  defp server(_), do: {:error, "FLEET_SEED_JSON: every server needs a non-empty \"name\""}

  defp host_type(name, value) do
    case Map.fetch(@host_types, value) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, "FLEET_SEED_JSON: #{name}: host_type must be one of server, vm (got #{inspect(value)})"}
    end
  end

  defp class(_name, class) when is_binary(class) and class != "", do: {:ok, class}
  defp class(name, _), do: {:error, "FLEET_SEED_JSON: #{name}: class must be a non-empty string"}

  defp string_list(owner, field, list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 != "")),
      do: {:ok, list},
      else: {:error, "FLEET_SEED_JSON: #{owner}: #{field} must be a list of strings"}
  end

  defp string_list(owner, field, _), do: {:error, "FLEET_SEED_JSON: #{owner}: #{field} must be a list of strings"}

  defp unique_names(servers) do
    case servers |> Enum.frequencies_by(& &1.name) |> Enum.filter(fn {_, n} -> n > 1 end) do
      [] -> {:ok, servers}
      dups -> {:error, "FLEET_SEED_JSON: server(s) listed twice: #{dups |> Enum.map(&elem(&1, 0)) |> Enum.join(", ")}"}
    end
  end

  # Derived in server order, so the declaration reads the same both ways.
  defp host_classes(nil, servers) do
    {:ok,
     Enum.reduce(servers, %{}, fn %{name: name, class: class}, acc ->
       Map.update(acc, class, [name], &(&1 ++ [name]))
     end)}
  end

  defp host_classes(%{} = classes, _servers) do
    Enum.reduce_while(classes, {:ok, %{}}, fn {class, names}, {:ok, acc} ->
      case string_list("host_classes", class, names) do
        {:ok, names} -> {:cont, {:ok, Map.put(acc, class, names)}}
        error -> {:halt, error}
      end
    end)
  end

  defp host_classes(_, _), do: {:error, "FLEET_SEED_JSON: host_classes must be an object"}

  # Only the role lists the declaration names: an absent role stays absent,
  # exactly as before (`role_hosts/1` defaults it to []).
  defp roles(map) do
    @roles
    |> Enum.filter(fn {key, _atom} -> Map.has_key?(map, key) end)
    |> Enum.reduce_while({:ok, %{}}, fn {key, atom}, {:ok, acc} ->
      case string_list("roles", key, Map.fetch!(map, key)) do
        {:ok, names} -> {:cont, {:ok, Map.put(acc, atom, names)}}
        error -> {:halt, error}
      end
    end)
  end

  defp decommissioned(nil), do: {:ok, nil}

  defp decommissioned(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"name" => name, "decommissioned_on" => on}, {:ok, acc}
      when is_binary(name) and name != "" and is_binary(on) ->
        {:cont, {:ok, acc ++ [%{name: name, decommissioned_on: on}]}}

      _, _ ->
        {:halt, {:error, "FLEET_SEED_JSON: decommissioned_servers entries need \"name\" and \"decommissioned_on\""}}
    end)
  end

  defp decommissioned(_), do: {:error, "FLEET_SEED_JSON: decommissioned_servers must be a list"}
end
