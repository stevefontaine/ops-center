defmodule OpsCenter.Infrastructure.Patroni do
  @moduledoc """
  Thin client for the Patroni REST API (HA topology source of truth).

  B-446: `GET /cluster` does NOT reliably return the whole-cluster view from
  any member — a raft-partitioned member keeps serving its **stale local DCS
  view**, including a false healthy state for itself. On 2026-07-02 this
  client (then first-reachable) answered "3 members, all streaming" from
  a compute host's wedged raft while the leader saw 2 members and no a compute host slot —
  a confidently-wrong healthy verdict during the exact incident it exists to
  observe. The B-207 lesson (always ask the leader for control-plane truth)
  applies to the tool itself.

  So: query EVERY candidate endpoint concurrently, surface disagreement between
  members (divergent views ARE the raft-partition tell), and decide the
  authoritative view by MAJORITY, never by a single member's word.

  ## B-2525: why a self-claimed leader is not enough

  Until 2026-11 the authoritative view was "the endpoint whose own entry is the
  leader". That trusts the claimant. On 2026-11-05 a compute host's raft thread wedged
  while it was the leader: the db voter+a compute host elected a compute host, but a compute host kept
  serving a stale view naming ITSELF leader with its own IP — so two endpoints
  each passed the old test, and whichever answered first won. The same day the
  pool rule attributed the leader's loopback PgBouncer rows to the wrong host.

  And the leader's own view is often unreachable anyway: a Firecracker VM cannot
  reach its OWN host's WireGuard IP (hairpin), so whenever the ops_center node
  runs on the leader's host there is no "leader's own view" to prefer. The
  PatroniMember converger requires an authoritative view, so on 2026-11-07 it
  sat inert for hours while a compute host was absent from the DCS.

  The rule now (`quorum/1`): count the voters (every member name any reachable
  view mentions) and require a strict majority of them —

    * a leader is confirmed when a majority of views NAME it as leader;
    * a member is confirmed when a majority of views LIST it.

  A wedged member contributes one view; it can neither elect itself nor keep
  itself listed. With fewer reachable views than a majority there is no
  verdict at all, and `leader_view` is false — callers that act (convergers)
  must treat that as "do nothing".

  Shared by `OpsCenter.Domain.FleetStatus.cluster_status` (the MCP read tool,
  B-350) and `OpsCenter.Monitoring.Rules.PatroniMemberUnhealthy` (the silent-HA-
  hole alert, B-358), so both read the cluster the same way.
  """

  alias OpsCenter.Domain.Server
  alias OpsCenter.Topology

  @rest_port 8008
  @timeout 3_000

  @type member :: %{optional(String.t()) => term()}
  @type view :: {String.t(), map()}

  @doc """
  Fetch the live Patroni cluster view.

  Returns `{:ok, result}` where `result` has:

    * `members` — normalized **string-keyed** member maps (stable MCP JSON
      contract)
    * `scope` / `source` — as before; `source` says which endpoint's view was
      selected and how the verdict was reached
    * `leader_view` — true when the leader and member set are confirmed by a
      majority of the voters (B-2525). Name kept for callers; it no longer
      means "this response came from the leader itself"
    * `quorum` — `%{leader, leader_votes, need, voters, confirmed_members,
      absent_members}` when a majority verdict exists, else `nil`.
      `absent_members` = names some view lists but the majority does not
    * `divergent` — true when reachable members DISAGREE about membership/
      state (the raft-partition tell); when true, `views` maps each endpoint
      to its member summary

  or `{:error, :unreachable}` if no member answered with a cluster payload.
  """
  @spec cluster() ::
          {:ok,
           %{
             :members => [member()],
             :scope => term(),
             :source => String.t(),
             :leader_view => boolean(),
             :divergent => boolean(),
             :quorum => map() | nil,
             optional(:views) => %{optional(String.t()) => String.t()}
           }}
          | {:error, term()}
  def cluster do
    case fetch_all(endpoints()) do
      [] ->
        {:error, :unreachable}

      views ->
        {:ok, resolve(views, configured_voter_names())}
    end
  end

  @doc """
  How many Patroni voters the fleet is configured with: Server rows carrying the
  `postgres` or `postgres_voter` capability (several hosts and the db voter today). The
  majority is taken over this, never over just the views that answered, so one
  stale view that lists only itself cannot be "a majority of one". 0 when the
  registry is unreadable, which leaves `quorum/2` counting the names it sees.
  `:patroni_configured_voters` overrides it (test seam / ops escape hatch).
  """
  @spec configured_voters() :: non_neg_integer()
  def configured_voters, do: length(configured_voter_names())

  @doc """
  The configured voters' NAMES (Server rows with the `postgres` or
  `postgres_voter` capability). B-2525: a voter whose Patroni is frozen serves
  no view at all, so no view lists it. Only the configured set can name it as
  absent (the 2026-11-08 freeze test showed `cannot auto-fail-over` but never
  `absent:a compute host`). `[]` when the registry is unreadable.
  `:patroni_configured_voters` overrides it (names, or a bare count).
  """
  @spec configured_voter_names() :: [String.t()]
  def configured_voter_names do
    case Application.get_env(:ops_center, :patroni_configured_voters) do
      names when is_list(names) ->
        names

      n when is_integer(n) ->
        # A bare count (older config / tests): no names to report.
        List.duplicate(nil, n)

      nil ->
        Server
        |> Ash.read!(authorize?: false)
        |> Enum.filter(fn s ->
          caps = get_in(s.metadata || %{}, ["capabilities"]) || []
          "postgres" in caps or "postgres_voter" in caps
        end)
        |> Enum.map(& &1.name)
    end
  rescue
    _ -> []
  end

  @doc """
  The whole verdict from a list of reachable views, without the network. This
  is what `cluster/0` returns inside `{:ok, _}`. Public for tests.
  """
  @spec resolve([view()], non_neg_integer() | [String.t() | nil]) :: map()
  def resolve(views, configured \\ 0) do
    {configured_voters, voter_names} =
      if is_list(configured),
        do: {length(configured), Enum.reject(configured, &is_nil/1)},
        else: {configured, []}

    divergent? = divergent?(views)
    {ip, body} = select_view(views, configured_voters)

    {members, leader_view?, quorum, note} =
      case quorum(views, configured_voters) do
        {:ok, q} ->
          confirmed = MapSet.new(q.confirmed_members)

          members =
            body["members"]
            |> Enum.filter(&MapSet.member?(confirmed, &1["name"]))
            |> Enum.map(&normalize_member/1)

          note = "majority: #{q.leader} leader by #{q.leader_votes}/#{q.voters} voters"

          {members, true, Map.put(q, :absent_members, absent_members(views, confirmed, voter_names)), note}

        :no_quorum ->
          {Enum.map(body["members"] || [], &normalize_member/1), false, nil, no_quorum_note(views, configured)}
      end

    base = %{
      members: members,
      scope: body["scope"],
      source: "patroni-rest #{ip}:#{@rest_port} (#{note})",
      leader_view: leader_view?,
      divergent: divergent?,
      quorum: quorum
    }

    if divergent?, do: Map.put(base, :views, summarize_views(views)), else: base
  end

  @doc """
  B-2525: the majority verdict over the reachable views, or `:no_quorum`.

  Voters are the configured voter count, raised to every member name any
  reachable view mentions; a strict majority of them (`need`) must name the
  same leader, and a member counts only
  if a majority of views list it. See the moduledoc for why a single
  self-claimed leader view can no longer decide. Public for tests.
  """
  @spec quorum([view()], non_neg_integer()) ::
          {:ok,
           %{
             leader: String.t(),
             leader_votes: pos_integer(),
             need: pos_integer(),
             voters: pos_integer(),
             confirmed_members: [String.t()]
           }}
          | :no_quorum
  def quorum(views, configured_voters \\ 0) do
    names_per_view = Enum.map(views, fn {_ip, body} -> member_names(body) end)
    seen = names_per_view |> Enum.concat() |> Enum.uniq() |> length()
    voters = max(seen, configured_voters)
    need = div(voters, 2) + 1

    leader_votes =
      views
      |> Enum.map(fn {_ip, body} -> leader_name(body) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies()

    case Enum.find(leader_votes, fn {_leader, votes} -> votes >= need end) do
      {leader, votes} when voters > 0 ->
        confirmed =
          names_per_view
          |> Enum.concat()
          |> Enum.frequencies()
          |> Enum.filter(fn {_name, count} -> count >= need end)
          |> Enum.map(fn {name, _} -> name end)
          |> Enum.sort()

        {:ok,
         %{
           leader: leader,
           leader_votes: votes,
           need: need,
           voters: voters,
           confirmed_members: confirmed
         }}

      _ ->
        :no_quorum
    end
  end

  # B-2: say WHY there is no verdict. On an installation whose hand-registered
  # servers carry no postgres capability, only the self-registered voter is
  # polled: a healthy cluster then reads "NO majority verdict" with nothing to
  # go on. Name the members the views list that were never polled.
  defp no_quorum_note(views, configured) when is_list(configured) do
    configured_names = Enum.reject(configured, &is_nil/1)

    if configured_names == [] do
      "NO majority verdict"
    else
      seen = views |> Enum.flat_map(fn {_ip, body} -> member_names(body) end) |> Enum.uniq()
      unpolled = Enum.sort(seen -- configured_names)
      answered = "#{length(views)} of #{length(configured)} configured voters answered"

      case unpolled do
        [] ->
          "NO majority verdict: #{answered}"

        names ->
          "NO majority verdict: #{answered}; never polled (no postgres capability in their " <>
            "server record, see FLEET_SEED_JSON): #{Enum.join(names, ", ")}"
      end
    end
  end

  defp no_quorum_note(_views, _count), do: "NO majority verdict"

  @doc """
  Select the view whose member DETAILS are reported (state, lag, tags). With a
  majority verdict: the confirmed leader's own view if reachable, else a view
  that names the confirmed leader — never a dissenting view. Without one: the
  leader's own view if any, else the first reachable. Membership itself is
  filtered by `quorum/1` in `resolve/1`, so a stale view chosen here can never
  re-admit an absent member. Public for tests.
  """
  @spec select_view([view()], non_neg_integer()) :: view()
  def select_view(views, configured_voters \\ 0) do
    case quorum(views, configured_voters) do
      {:ok, %{leader: leader}} ->
        Enum.find(views, &(leader_view?(&1) and leader_name(elem(&1, 1)) == leader)) ||
          Enum.find(views, &(leader_name(elem(&1, 1)) == leader))

      :no_quorum ->
        Enum.find(views, &leader_view?/1) || hd(views)
    end
  end

  # Names some reachable view lists but the majority does not: the member a
  # wedged node keeps reporting as present (itself, typically).
  # B-2525: plus every configured voter the majority does not confirm, even one
  # that NO view lists (a frozen member serves no view).
  defp absent_members(views, confirmed, voter_names) do
    views
    |> Enum.flat_map(fn {_ip, body} -> member_names(body) end)
    |> Kernel.++(voter_names)
    |> Enum.uniq()
    |> Enum.reject(&(is_nil(&1) or MapSet.member?(confirmed, &1)))
    |> Enum.sort()
  end

  defp member_names(body), do: Enum.map(body["members"] || [], & &1["name"])

  defp leader_name(body) do
    Enum.find_value(body["members"] || [], fn m -> if m["role"] == "leader", do: m["name"] end)
  end

  @doc """
  True when this view was served by the member it names as leader: some member
  is the leader AND its advertised host is the endpoint that answered. A wedged
  ex-leader passes this too (B-2525), which is why it only breaks ties now and
  never decides on its own. Public for tests.
  """
  @spec leader_view?(view()) :: boolean()
  def leader_view?({ip, body}) do
    Enum.any?(body["members"] || [], fn m -> m["role"] == "leader" and m["host"] == ip end)
  end

  @doc """
  True when reachable members disagree about the cluster — different member
  sets, roles, or states. A raft-partitioned member serving a stale local view
  (the 2026-07-02 a compute host state) shows up here even when every individual
  response looks internally healthy. Public for tests.
  """
  @spec divergent?([view()]) :: boolean()
  def divergent?(views) do
    views
    |> Enum.map(fn {_ip, body} -> view_signature(body) end)
    |> Enum.uniq()
    |> length() > 1
  end

  defp view_signature(body) do
    (body["members"] || [])
    |> Enum.map(fn m -> {m["name"], m["role"], m["state"]} end)
    |> Enum.sort()
  end

  defp summarize_views(views) do
    Map.new(views, fn {ip, body} ->
      summary =
        Enum.map_join(body["members"] || [], ", ", fn m ->
          "#{m["name"]}=#{m["role"]}/#{m["state"]}"
        end)

      {ip, summary}
    end)
  end

  @doc """
  Candidate Patroni REST endpoints (host WireGuard IPs). Derived from the Server
  registry via `Topology.wireguard_ip`; non-Patroni hosts simply fail and we move
  on. An explicit `:patroni_rest_endpoints` config overrides the registry (ops
  escape hatch + test seam — set `[]` to exercise the no-endpoint path without
  touching the network).
  """
  @spec endpoints() :: [String.t()]
  def endpoints do
    case Application.get_env(:ops_center, :patroni_rest_endpoints) do
      nil ->
        # B-2839: only hosts that actually RUN Patroni answer :8008. Polling
        # everything else is pure misdirected traffic — build hosts refuse
        # (:8008 has no listener → econnrefused) and decommissioned servers
        # are unreachable (ehostunreach) — ~190 failures/day, all counted by
        # the transport_error_class log rule. Patroni runs exactly where the
        # postgres capability is (compute members: `postgres`; raft voters:
        # `postgres_voter`), so the registry's own capability metadata scopes
        # the list. An explicit `:patroni_rest_endpoints` config still
        # overrides (ops_center's own checkout is not a Server row).
        Server
        |> Ash.read!(authorize?: false)
        |> Enum.filter(fn server ->
          caps = server.metadata[:capabilities] || server.metadata["capabilities"] || []
          "postgres" in caps or "postgres_voter" in caps
        end)
        |> Enum.map(& &1.name)
        |> Enum.map(&Topology.wireguard_ip/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      list when is_list(list) ->
        list
    end
  end

  # B-446: query every endpoint concurrently — one view is not truth. Wall
  # time is one @timeout, not endpoints × @timeout.
  defp fetch_all(endpoints) do
    endpoints
    |> Task.async_stream(&fetch_one/1,
      max_concurrency: max(length(endpoints), 1),
      ordered: true,
      timeout: @timeout + 1_000,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, {:ok, view}} -> [view]
      _ -> []
    end)
  end

  defp fetch_one(ip) do
    url = "http://#{ip}:#{@rest_port}/cluster"

    case Req.get(url, receive_timeout: @timeout, retry: false) do
      {:ok, %Req.Response{status: 200, body: %{"members" => _} = body}} ->
        {:ok, {ip, body}}

      _ ->
        :error
    end
  end

  @doc "Normalize a raw Patroni member object to the stable string-keyed shape."
  @spec normalize_member(map()) :: member()
  def normalize_member(m) do
    tags = m["tags"] || %{}

    %{
      "member" => m["name"],
      "role" => m["role"],
      "state" => m["state"],
      "host" => m["host"],
      "timeline" => m["timeline"],
      "lag" => m["lag"],
      "leader" => m["role"] == "leader",
      "nofailover" => Map.get(tags, "nofailover", false),
      "nosync" => Map.get(tags, "nosync", false),
      "noloadbalance" => Map.get(tags, "noloadbalance", false)
    }
  end
end
