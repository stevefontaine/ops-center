defmodule OpsCenter.Infrastructure.PatroniTest do
  @moduledoc """
  B-446: the cluster view must be leader-truth, and disagreement between
  members must be surfaced — a raft-partitioned member serves a stale
  local view that looks internally healthy (the 2026-07-02 server4
  state: it claimed "3 members, all streaming" while the leader saw 2).

  Exercises the pure selection/divergence core — no network.
  """
  use ExUnit.Case, async: true

  alias OpsCenter.Infrastructure.Patroni

  defp body(members) do
    %{
      "members" =>
        Enum.map(members, fn {name, role, state, host} ->
          %{"name" => name, "role" => role, "state" => state, "host" => host}
        end),
      "scope" => "ops_infra"
    }
  end

  # The 2026-07-02 incident, verbatim: leader + server3 agree (2 members),
  # the partitioned server4 serves a stale 3-member view including itself.
  defp incident_views do
    truthful = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server5", "leader", "running", "10.80.5.1"}
    ]

    stale = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server4", "replica", "streaming", "10.80.4.1"},
      {"server5", "leader", "running", "10.80.5.1"}
    ]

    [
      {"10.80.3.1", body(truthful)},
      {"10.80.4.1", body(stale)},
      {"10.80.5.1", body(truthful)}
    ]
  end

  describe "leader_view?/1" do
    test "true only when the answering endpoint's own member entry is the leader" do
      [s3, s4, s5] = incident_views()

      refute Patroni.leader_view?(s3)
      refute Patroni.leader_view?(s4)
      assert Patroni.leader_view?(s5)
    end
  end

  describe "select_view/1" do
    test "prefers the leader's own view even when a stale member answered first" do
      assert {"10.80.5.1", _} = Patroni.select_view(incident_views())
    end

    test "the stale member's view is selected only when it is the sole responder" do
      [_s3, s4, _s5] = incident_views()

      assert {"10.80.4.1", _} = Patroni.select_view([s4])
      refute Patroni.leader_view?(s4)
    end
  end

  # ── B-2525: majority verdict ──────────────────────────────────────────

  # 2026-11-05 12:25: server5 (the leader) wedged; server3+server4 elected
  # server4. server5 keeps serving its stale view, naming ITSELF leader at its
  # own IP — so it passes leader_view?/1 exactly like the real leader does.
  defp nov5_views do
    truthful = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server4", "leader", "running", "10.80.4.1"}
    ]

    wedged = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server4", "replica", "streaming", "10.80.4.1"},
      {"server5", "leader", "running", "10.80.5.1"}
    ]

    %{
      s3: {"10.80.3.1", body(truthful)},
      s4: {"10.80.4.1", body(truthful)},
      s5: {"10.80.5.1", body(wedged)}
    }
  end

  # 2026-11-07 04:31: server5 (a replica) wedged; its stale view still names
  # server4 leader and lists itself streaming.
  defp nov7_views do
    truthful = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server4", "leader", "running", "10.80.4.1"}
    ]

    wedged = [
      {"server3", "replica", "streaming", "10.80.3.1"},
      {"server4", "leader", "running", "10.80.4.1"},
      {"server5", "replica", "streaming", "10.80.5.1"}
    ]

    %{
      s3: {"10.80.3.1", body(truthful)},
      s4: {"10.80.4.1", body(truthful)},
      s5: {"10.80.5.1", body(wedged)}
    }
  end

  defp names(result), do: result.members |> Enum.map(& &1["member"]) |> Enum.sort()

  describe "B-2525 quorum/1 and resolve/1" do
    test "Nov 5, all views reachable: the wedged self-claimed leader is outvoted" do
      %{s3: s3, s4: s4, s5: s5} = nov5_views()

      # s5 answering FIRST used to win select_view outright.
      result = Patroni.resolve([s5, s3, s4])

      assert result.leader_view
      assert result.quorum.leader == "server4"
      assert names(result) == ["server3", "server4"]
      assert result.divergent
      assert {"10.80.4.1", _} = Patroni.select_view([s5, s3, s4])
    end

    test "Nov 5 from the server5 ops_center VM (hairpin hides s5): server5 is absent" do
      %{s3: s3, s4: s4} = nov5_views()

      result = Patroni.resolve([s3, s4])

      assert result.leader_view
      assert names(result) == ["server3", "server4"]
    end

    test "Nov 5 from the server4 VM (hairpin hides the real leader): no verdict, not a wrong one" do
      %{s3: s3, s5: s5} = nov5_views()

      # 1 vote for server4, 1 for server5, 3 voters → need 2: nobody wins.
      assert Patroni.quorum([s3, s5]) == :no_quorum
      refute Patroni.resolve([s3, s5]).leader_view
    end

    test "Nov 7 from the server4 VM: the stale view cannot keep server5 listed" do
      %{s3: s3, s5: s5} = nov7_views()

      result = Patroni.resolve([s3, s5])

      # Both views agree server4 leads, so the verdict is confirmed even
      # though the leader's own view is unreachable from this VM…
      assert result.leader_view
      assert result.quorum.leader == "server4"
      # …and server5 appears in only 1 of 3 voters' views.
      assert names(result) == ["server3", "server4"]
    end

    test "a frozen member that no view lists is still named absent (configured voters)" do
      # 2026-11-08 freeze test: server5's Patroni was SIGSTOPped, so it served no
      # view. Only server3 and server4 answered, both listing just themselves.
      %{s3: s3, s4: s4} = nov7_views()

      result = Patroni.resolve([s3, s4], ["server3", "server4", "server5"])

      assert result.leader_view
      assert result.quorum.absent_members == ["server5"]
      # A bare count can't name anyone: unchanged old behaviour.
      assert Patroni.resolve([s3, s4], 3).quorum.absent_members == []
    end

    test "the majority verdict names the member that dropped out" do
      %{s3: s3, s5: s5} = nov7_views()

      assert Patroni.resolve([s3, s5], 3).quorum.absent_members == ["server5"]
    end

    test "Nov 7 with every view reachable" do
      %{s3: s3, s4: s4, s5: s5} = nov7_views()

      assert names(Patroni.resolve([s5, s4, s3])) == ["server3", "server4"]
    end

    test "a healthy cluster is confirmed from any two views" do
      healthy =
        body([
          {"server3", "replica", "streaming", "10.80.3.1"},
          {"server4", "leader", "running", "10.80.4.1"},
          {"server5", "replica", "streaming", "10.80.5.1"}
        ])

      result = Patroni.resolve([{"10.80.3.1", healthy}, {"10.80.5.1", healthy}])

      assert result.leader_view
      refute result.divergent
      assert names(result) == ["server3", "server4", "server5"]
    end

    test "one reachable view is never a verdict, however healthy it looks" do
      [_s3, s4, _s5] = incident_views()

      assert Patroni.quorum([s4]) == :no_quorum
      result = Patroni.resolve([s4])
      refute result.leader_view
      assert result.quorum == nil
    end

    test "a lone view naming only itself is not a majority once the voter count is configured" do
      lone = {"10.80.5.1", body([{"server5", "leader", "running", "10.80.5.1"}])}

      # Counting only names seen, this is "1 voter, 1 vote" — a majority of one.
      assert {:ok, _} = Patroni.quorum([lone])
      # The fleet has 3 voters; cluster/0 passes that in.
      assert Patroni.quorum([lone], 3) == :no_quorum
      refute Patroni.resolve([lone], 3).leader_view
    end

    test "the 2026-07-02 incident still resolves to the leader's truth" do
      result = Patroni.resolve(incident_views())

      assert result.leader_view
      assert result.quorum.leader == "server5"
      assert names(result) == ["server3", "server5"]
    end
  end

  describe "divergent?/1" do
    test "the incident state is divergent" do
      assert Patroni.divergent?(incident_views())
    end

    test "agreeing members are not divergent" do
      [s3, _s4, s5] = incident_views()

      refute Patroni.divergent?([s3, s5])
    end

    test "a single view cannot be divergent" do
      [_s3, s4, _s5] = incident_views()

      refute Patroni.divergent?([s4])
    end

    test "same members but different state is divergent" do
      a = {"10.80.3.1", body([{"server4", "replica", "streaming", "10.80.4.1"}])}
      b = {"10.80.5.1", body([{"server4", "replica", "start failed", "10.80.4.1"}])}

      assert Patroni.divergent?([a, b])
    end
  end

  describe "B-2 why there is no majority" do
    # A healthy cluster on an installation whose compute hosts were registered
    # by hand: their server rows carry no postgres capability, so only the
    # self-registered voter is a configured voter and only it is polled.
    defp healthy_three do
      body([
        {"server1", "leader", "running", "10.80.1.1"},
        {"server2", "replica", "streaming", "10.80.2.1"},
        {"server3", "replica", "streaming", "10.80.3.1"}
      ])
    end

    test "names the members that were never polled because their record lacks the capability" do
      result = Patroni.resolve([{"10.80.3.1", healthy_three()}], ["server3"])

      refute result.leader_view
      assert result.source =~ "NO majority verdict"
      assert result.source =~ "server1, server2"
      assert result.source =~ "no postgres capability"
    end

    test "says how many configured voters answered when every member is a configured voter" do
      result =
        Patroni.resolve([{"10.80.3.1", healthy_three()}], ["server1", "server2", "server3"])

      refute result.leader_view
      assert result.source =~ "NO majority verdict"
      assert result.source =~ "1 of 3 configured voters answered"
      refute result.source =~ "no postgres capability"
    end

    test "a bare count keeps the old note (no names to report)" do
      result = Patroni.resolve([{"10.80.3.1", healthy_three()}], 3)

      assert result.source =~ "(NO majority verdict)"
    end

    test "a majority verdict is unchanged" do
      views = [{"10.80.1.1", healthy_three()}, {"10.80.3.1", healthy_three()}]

      result = Patroni.resolve(views, ["server1", "server2", "server3"])

      assert result.leader_view
      assert result.source =~ "majority: server1 leader by 2/3 voters"
    end
  end
end
