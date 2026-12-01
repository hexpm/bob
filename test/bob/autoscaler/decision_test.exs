defmodule Bob.Autoscaler.DecisionTest do
  use ExUnit.Case, async: true

  alias Bob.Autoscaler.Decision

  @now ~U[2026-11-30 12:00:00Z]

  defp ago(seconds), do: DateTime.add(@now, -seconds, :second)

  defp arch(opts \\ []) do
    %{
      queued_weight: Keyword.get(opts, :queued, 0),
      agent_weights: Keyword.get(opts, :agents, []),
      running_weight: Keyword.get(opts, :running, 0)
    }
  end

  defp scale_up(archs, opts \\ []) do
    archs = Map.merge(%{"amd64" => arch(), "arm64" => arch()}, archs)

    Decision.scale_up(archs,
      max_agents: Keyword.get(opts, :max_agents, %{"amd64" => 5, "arm64" => 5}),
      budget_blocked?: Keyword.get(opts, :budget_blocked?, false),
      manifest_queued?: Keyword.get(opts, :manifest_queued?, false)
    )
  end

  describe "scale_up/2" do
    test "creates nothing with nothing queued" do
      assert scale_up(%{}) == []
    end

    test "creates a small agent for an arch with queued work and no agent" do
      assert scale_up(%{"arm64" => arch(queued: 10)}) == [{"arm64", :small}]
    end

    test "adds large agents for the weight a new small agent can't take" do
      # 20 of 120 fits the small agent, 100 needs two of 75.
      assert scale_up(%{"amd64" => arch(queued: 120)}) ==
               [{"amd64", :small}, {"amd64", :large}, {"amd64", :large}]
    end

    test "creates one large agent per large weight beyond the capacity left" do
      # Capacity is 20 - 15 running = 5, so 165 needs ceil(160 / 80) = 2.
      archs = %{"arm64" => arch(queued: 165, agents: [20], running: 15)}
      assert scale_up(archs) == [{"arm64", :large}, {"arm64", :large}]

      archs = %{"arm64" => arch(queued: 166, agents: [20], running: 15)}
      assert length(scale_up(archs)) == 3
    end

    test "creates nothing while the capacity covers the queue" do
      assert scale_up(%{"amd64" => arch(queued: 95, agents: [20, 75])}) == []
    end

    test "stays within max_agents" do
      archs = %{"amd64" => arch(queued: 1_000, agents: [20, 75])}

      assert scale_up(archs, max_agents: %{"amd64" => 3}) == [{"amd64", :large}]
      assert scale_up(archs, max_agents: %{"amd64" => 2}) == []
      assert scale_up(archs, max_agents: %{"amd64" => 1}) == []
    end

    test "creates nothing for an arch with max_agents 0 or missing" do
      archs = %{"amd64" => arch(queued: 100), "arm64" => arch(queued: 100)}
      assert scale_up(archs, max_agents: %{"amd64" => 0}) == []
    end

    test "creates at most 4 agents per arch per tick" do
      archs = %{"amd64" => arch(queued: 10_000), "arm64" => arch(queued: 10_000, agents: [20])}
      creates = scale_up(archs, max_agents: %{"amd64" => 20, "arm64" => 20})

      assert Enum.filter(creates, &match?({"amd64", _}, &1)) ==
               [{"amd64", :small}, {"amd64", :large}, {"amd64", :large}, {"amd64", :large}]

      assert Enum.filter(creates, &match?({"arm64", _}, &1)) ==
               List.duplicate({"arm64", :large}, 4)
    end

    test "creates a small amd64 agent for queued manifests when no arch has an agent" do
      assert scale_up(%{}, manifest_queued?: true) == [{"amd64", :small}]
    end

    test "leaves queued manifests to an alive agent of either arch" do
      assert scale_up(%{"arm64" => arch(agents: [20])}, manifest_queued?: true) == []
      assert scale_up(%{"amd64" => arch(agents: [20])}, manifest_queued?: true) == []
    end

    test "doesn't add a manifest agent to an amd64 agent it creates anyway" do
      assert scale_up(%{"amd64" => arch(queued: 5)}, manifest_queued?: true) ==
               [{"amd64", :small}]
    end

    test "creates no manifest agent when amd64 has max_agents 0" do
      assert scale_up(%{}, manifest_queued?: true, max_agents: %{"arm64" => 5}) == []
    end

    test "creates nothing while the budget is used up" do
      archs = %{"amd64" => arch(queued: 500), "arm64" => arch(queued: 500)}
      assert scale_up(archs, budget_blocked?: true, manifest_queued?: true) == []
    end
  end

  describe "budget_blocked?/3" do
    test "blocks once agents ran more than the budget in the last 24 hours" do
      # 30 vCPUs for 10 hours is 300 vCPU-hours.
      agents = [
        %{machine_type: "c3d-highcpu-30", running_since: ago(10 * 3600), running_until: @now}
      ]

      assert Decision.vcpu_seconds(agents, @now) == 300 * 3600
      refute Decision.budget_blocked?(agents, 300, @now)
      assert Decision.budget_blocked?(agents, 299, @now)
    end

    test "counts only the part of the last 24 hours an agent ran" do
      agents = [
        # 8 vCPUs, 2 of its 4 hours within the window
        %{
          machine_type: "n4a-highcpu-8",
          running_since: ago(26 * 3600),
          running_until: ago(22 * 3600)
        },
        # gone before the window
        %{
          machine_type: "n4a-highcpu-32",
          running_since: ago(30 * 3600),
          running_until: ago(25 * 3600)
        },
        # never seen running
        %{machine_type: "n4a-highcpu-32", running_since: nil, running_until: nil}
      ]

      assert Decision.vcpu_seconds(agents, @now) == 8 * 2 * 3600
    end
  end

  describe "retire/1" do
    defp retire(opts) do
      Decision.retire(
        Map.merge(
          %{queued?: false, other_alive?: false, idle_seconds: 0, version_differs?: false},
          Map.new(opts)
        )
      )
    end

    test "grants an agent of an arch with another alive agent" do
      assert retire(other_alive?: true) == {:grant, :retired}
    end

    test "grants the last agent after 30 idle minutes" do
      assert retire(idle_seconds: 29 * 60 + 59) == :deny
      assert retire(idle_seconds: 30 * 60) == {:grant, :retired}
    end

    test "grants an agent on another commit than the master" do
      assert retire(version_differs?: true) == {:grant, :version}
    end

    test "denies every agent while work is queued for the arch" do
      assert retire(queued?: true, other_alive?: true, idle_seconds: 3600, version_differs?: true) ==
               :deny
    end
  end

  describe "reap/3" do
    test "selects jobs of a missing bob-agent instance that started over 2 minutes ago" do
      jobs = [
        %{id: 1, agent: "bob-agent-amd64-gone", started_at: ago(121)},
        %{id: 2, agent: "bob-agent-amd64-gone", started_at: ago(60)},
        %{id: 3, agent: "bob-agent-amd64-alive", started_at: ago(600)},
        %{id: 4, agent: nil, started_at: ago(600)},
        %{id: 5, agent: "bob-amd64", started_at: ago(600)}
      ]

      assert Decision.reap(jobs, ["bob-agent-amd64-alive"], @now) == [1]
    end
  end

  describe "standard_only?/4" do
    defp preempted(times, opts \\ []) do
      for time <- times do
        %{
          arch: Keyword.get(opts, :arch, "amd64"),
          zone: Keyword.get(opts, :zone, "us-central1-a"),
          preempted_at: time
        }
      end
    end

    defp standard_only?(agents), do: Decision.standard_only?(agents, "amd64", "us-central1", @now)

    test "skips Spot for an hour after the second preemption within an hour" do
      refute standard_only?([])
      refute standard_only?(preempted([ago(60)]))
      assert standard_only?(preempted([ago(50 * 60), ago(5 * 60)]))

      # The second preemption was 50 minutes ago, the first 100 minutes ago.
      assert standard_only?(preempted([ago(100 * 60), ago(50 * 60)]))

      # Over an hour apart.
      refute standard_only?(preempted([ago(130 * 60), ago(50 * 60)]))

      # The hour after the second one has passed.
      refute standard_only?(preempted([ago(90 * 60), ago(70 * 60)]))
    end

    test "counts only the arch's preemptions in the region" do
      agents =
        preempted([ago(50 * 60)], zone: "us-central1-f") ++
          preempted([ago(5 * 60)], zone: "us-east1-b") ++
          preempted([ago(5 * 60)], arch: "arm64") ++
          [%{arch: "amd64", zone: "us-central1-a", preempted_at: nil}]

      refute standard_only?(agents)
      assert standard_only?(agents ++ preempted([ago(10 * 60)], zone: "us-central1-b"))
    end
  end

  test "regions and zones" do
    assert Enum.map(Decision.regions("amd64"), &elem(&1, 0)) ==
             ["us-central1", "us-east1", "us-west1"]

    refute "us-west1-b" in Decision.zones("amd64")
    assert "us-west1-b" in Decision.zones("arm64")
    assert Decision.region("us-east1-d") == "us-east1"
  end

  test "agent sizes" do
    assert Decision.weight("c3d-highcpu-8") == 20
    assert Decision.weight("c3d-highcpu-30") == 75
    assert Decision.weight("n4a-highcpu-32") == 80
    assert Decision.weight("e2-standard-4") == 0
    assert Decision.vcpus("c3d-highcpu-30") == 30
    assert Decision.vcpus("n4a-highcpu-8") == 8
  end
end
