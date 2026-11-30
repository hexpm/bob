defmodule Bob.PromEx.Plugins.AutoscalerTest do
  # These tests change the vCPU-hour budget in the application environment.
  use Bob.DataCase, async: false

  alias Bob.Autoscaler.Agent
  alias Bob.PromEx.Plugins.Autoscaler, as: AutoscalerPlugin

  setup do
    budget = Application.get_env(:bob, :autoscaler_vcpu_hour_budget)
    max_agents = Application.get_env(:bob, :autoscaler_max_agents)

    on_exit(fn ->
      Application.put_env(:bob, :autoscaler_vcpu_hour_budget, budget)
      Application.put_env(:bob, :autoscaler_max_agents, max_agents)
    end)

    :ok
  end

  defp insert_agent(name, attrs) do
    now = DateTime.utc_now()

    defaults = %{
      name: name,
      arch: "amd64",
      zone: "us-central1-a",
      machine_type: "c3d-highcpu-8",
      provisioning_model: "SPOT",
      status: "RUNNING",
      running_since: DateTime.add(now, -3600, :second),
      running_until: now
    }

    Repo.insert!(struct(Agent, Map.merge(defaults, Map.new(attrs))))
  end

  defp scrape(metrics_fun) do
    name = :"#{__MODULE__}.Metrics"
    start_supervised!(PromEx.Storage.Core.child_spec(name, metrics_fun.()))
    fn -> PromEx.Storage.Core.scrape(name) end
  end

  test "reports alive agents and zeroes for the usual series" do
    Application.put_env(:bob, :autoscaler_vcpu_hour_budget, 800)
    Application.put_env(:bob, :autoscaler_max_agents, %{"amd64" => 0, "arm64" => 4})

    scrape =
      scrape(fn ->
        []
        |> AutoscalerPlugin.polling_metrics()
        |> List.wrap()
        |> Enum.flat_map(& &1.metrics)
      end)

    insert_agent("bob-agent-amd64-a", [])
    insert_agent("bob-agent-amd64-b", [])

    insert_agent("bob-agent-arm64-a",
      arch: "arm64",
      machine_type: "n4a-highcpu-32",
      status: "STAGING"
    )

    insert_agent("bob-agent-amd64-gone", gone_at: DateTime.utc_now())

    assert AutoscalerPlugin.execute_agent_metrics() == :ok
    output = scrape.()

    assert output =~
             ~s(bob_agents{arch="amd64",machine_type="c3d-highcpu-8",provisioning_model="SPOT",status="RUNNING"} 2\n)

    assert output =~
             ~s(bob_agents{arch="arm64",machine_type="n4a-highcpu-32",provisioning_model="SPOT",status="STAGING"} 1\n)

    assert output =~
             ~s(bob_agents{arch="arm64",machine_type="n4a-highcpu-8",provisioning_model="STANDARD",status="RUNNING"} 0\n)

    assert output =~ ~s(bob_autoscaler_budget_blocked 0\n)
    assert output =~ ~s(bob_autoscaler_max_agents{arch="amd64"} 0\n)
    assert output =~ ~s(bob_autoscaler_max_agents{arch="arm64"} 4\n)
  end

  test "reports the budget as blocked once agents ran past it" do
    # 4 agents of 8 vCPUs for an hour is 32 vCPU-hours.
    Application.put_env(:bob, :autoscaler_vcpu_hour_budget, 31)
    ref = :telemetry_test.attach_event_handlers(self(), [[:bob, :autoscaler, :budget]])
    on_exit(fn -> :telemetry.detach(ref) end)

    for i <- 1..4, do: insert_agent("bob-agent-amd64-#{i}", gone_at: DateTime.utc_now())

    assert AutoscalerPlugin.execute_agent_metrics() == :ok
    assert_received {[:bob, :autoscaler, :budget], ^ref, %{blocked: 1}, %{}}
  end

  test "a zero creates the counter series" do
    scrape =
      scrape(fn ->
        []
        |> AutoscalerPlugin.event_metrics()
        |> List.wrap()
        |> Enum.flat_map(& &1.metrics)
      end)

    assert AutoscalerPlugin.initialize_counters() == :ignore
    output = scrape.()

    assert output =~
             ~s(bob_agent_creates_total{arch="arm64",provisioning_model="SPOT",result="stockout",zone="us-central1-f"} 0\n)

    assert output =~ ~s(bob_agent_spot_fallbacks_total{arch="amd64",reason="preemptions"} 0\n)
    assert output =~ ~s(bob_agent_deletes_total{arch="arm64",reason="version"} 0\n)

    assert output =~
             ~s(bob_agent_preemptions_total{arch="arm64",machine_type="n4a-highcpu-32"} 0\n)

    assert output =~ ~s(bob_agent_reaped_jobs_total{arch="amd64"} 0\n)
    assert output =~ ~s(bob_autoscaler_ticks_total 0\n)
    assert output =~ ~s(bob_agent_create_failures_total{arch="amd64",reason="quota"} 0\n)

    assert output =~
             ~s(bob_agent_creates_total{arch="arm64",provisioning_model="STANDARD",result="quota",zone="us-west1-b"} 0\n)

    refute output =~ ~s(arch="amd64",provisioning_model="SPOT",result="ok",zone="us-west1-b")
    assert output =~ ~s(bob_agent_template_errors_total{arch="arm64"} 0\n)

    assert output =~
             ~s(bob_agent_vcpu_seconds_total{arch="amd64",machine_type="c3d-highcpu-30",provisioning_model="STANDARD"} 0\n)
  end
end
