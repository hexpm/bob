defmodule Bob.PromEx.Plugins.Autoscaler do
  @moduledoc """
  PromEx plugin for the build agents `Bob.Autoscaler` runs, on the master.

  The counters come from the replica running the autoscaler's tick and are
  sums of each event's `:count` or `:vcpu_seconds` measurement.
  `initialize_counters/0` creates their series at zero, so Prometheus'
  `increase()` sees the first event.

  `bob_agents` and `bob_autoscaler_budget_blocked` are polled from the
  `agents` table, and `bob_autoscaler_max_agents` from the configuration, on
  every master replica.
  """

  use PromEx.Plugin

  alias Bob.Autoscaler.{Agent, Decision}

  @provisioning_models ["SPOT", "STANDARD"]
  @create_results ["ok", "stockout", "quota", "error"]
  @failure_reasons ["stockout", "quota", "error"]
  @fallback_reasons ["stockout", "preemptions"]
  @delete_reasons ["retired", "version", "stopped"]
  @statuses ["PROVISIONING", "STAGING", "RUNNING", "STOPPING", "TERMINATED"]

  @impl true
  def event_metrics(_opts) do
    Event.build(:bob_autoscaler_event_metrics, [
      sum("bob.agent.vcpu.seconds.total",
        event_name: [:bob, :autoscaler, :usage],
        measurement: :vcpu_seconds,
        description: "vCPU-seconds agents ran in STAGING or RUNNING.",
        tags: [:arch, :provisioning_model, :machine_type]
      ),
      sum("bob.agent.creates.total",
        event_name: [:bob, :autoscaler, :create],
        measurement: :count,
        description: "Agent create attempts by zone and result.",
        tags: [:arch, :provisioning_model, :zone, :result]
      ),
      sum("bob.agent.create.failures.total",
        event_name: [:bob, :autoscaler, :create_failure],
        measurement: :count,
        description:
          "Agent creates that got no VM in any region with either provisioning model, by the worst result: error, then quota, then stockout.",
        tags: [:arch, :reason]
      ),
      sum("bob.agent.spot.fallbacks.total",
        event_name: [:bob, :autoscaler, :spot_fallback],
        measurement: :count,
        description: "Creates that moved on from Spot to on-demand, by reason.",
        tags: [:arch, :reason]
      ),
      sum("bob.agent.deletes.total",
        event_name: [:bob, :autoscaler, :delete],
        measurement: :count,
        description: "Agents the master deleted, by reason.",
        tags: [:arch, :reason]
      ),
      sum("bob.agent.preemptions.total",
        event_name: [:bob, :autoscaler, :preemption],
        measurement: :count,
        description: "Spot agents that disappeared without the master deleting them.",
        tags: [:arch, :machine_type]
      ),
      sum("bob.autoscaler.ticks.total",
        event_name: [:bob, :autoscaler, :tick],
        measurement: :count,
        description: "Autoscaler ticks finished by the replica holding the lock."
      ),
      sum("bob.agent.template.errors.total",
        event_name: [:bob, :autoscaler, :template_error],
        measurement: :count,
        description:
          "Ticks whose creates for an arch were skipped because its instance template couldn't be read.",
        tags: [:arch]
      ),
      sum("bob.agent.reaped.jobs.total",
        event_name: [:bob, :autoscaler, :reap],
        measurement: :count,
        description: "Running jobs requeued because their agent was gone.",
        tags: [:arch]
      )
    ])
  end

  @impl true
  def polling_metrics(opts) do
    poll_rate = Keyword.get(opts, :poll_rate, 15_000)

    Polling.build(
      :bob_autoscaler_polling_metrics,
      poll_rate,
      {__MODULE__, :execute_agent_metrics, []},
      [
        last_value("bob.agents",
          event_name: [:bob, :autoscaler, :agents],
          measurement: :count,
          description: "Agent instances by Compute Engine status.",
          tags: [:arch, :provisioning_model, :machine_type, :status]
        ),
        last_value("bob.autoscaler.max.agents",
          event_name: [:bob, :autoscaler, :max_agents],
          measurement: :count,
          description: "The most agents the autoscaler may run for an arch.",
          tags: [:arch]
        ),
        last_value("bob.autoscaler.budget.blocked",
          event_name: [:bob, :autoscaler, :budget],
          measurement: :blocked,
          description: "1 while the vCPU-hour budget stops agent creates."
        )
      ]
    )
  end

  @doc """
  Reports a zero for every counter series. Started as a child after
  `Bob.PromEx`, on the master like this plugin.
  """
  def initialize_counters() do
    for arch <- Decision.archs() do
      machine_types = machine_types(arch)

      for model <- @provisioning_models, machine_type <- machine_types do
        :telemetry.execute([:bob, :autoscaler, :usage], %{vcpu_seconds: 0}, %{
          arch: arch,
          provisioning_model: model,
          machine_type: machine_type
        })
      end

      for model <- @provisioning_models,
          zone <- Decision.zones(arch),
          result <- @create_results do
        :telemetry.execute([:bob, :autoscaler, :create], %{count: 0}, %{
          arch: arch,
          provisioning_model: model,
          zone: zone,
          result: result
        })
      end

      for reason <- @fallback_reasons do
        :telemetry.execute([:bob, :autoscaler, :spot_fallback], %{count: 0}, %{
          arch: arch,
          reason: reason
        })
      end

      for reason <- @delete_reasons do
        :telemetry.execute([:bob, :autoscaler, :delete], %{count: 0}, %{
          arch: arch,
          reason: reason
        })
      end

      for machine_type <- machine_types do
        :telemetry.execute([:bob, :autoscaler, :preemption], %{count: 0}, %{
          arch: arch,
          machine_type: machine_type
        })
      end

      :telemetry.execute([:bob, :autoscaler, :reap], %{count: 0}, %{arch: arch})
      :telemetry.execute([:bob, :autoscaler, :template_error], %{count: 0}, %{arch: arch})

      for reason <- @failure_reasons do
        :telemetry.execute([:bob, :autoscaler, :create_failure], %{count: 0}, %{
          arch: arch,
          reason: reason
        })
      end
    end

    :telemetry.execute([:bob, :autoscaler, :tick], %{count: 0}, %{})

    :ignore
  end

  @doc false
  def execute_agent_metrics() do
    max_agents = Application.get_env(:bob, :autoscaler_max_agents, %{})

    for arch <- Decision.archs() do
      :telemetry.execute(
        [:bob, :autoscaler, :max_agents],
        %{count: Map.get(max_agents, arch, 0)},
        %{
          arch: arch
        }
      )
    end

    now = DateTime.utc_now()
    agents = Bob.Repo.all(Agent)

    counts =
      agents
      |> Enum.filter(&is_nil(&1.gone_at))
      |> Enum.frequencies_by(&{&1.arch, &1.provisioning_model, &1.machine_type, &1.status})

    # Zeroes for every usual series and every one seen in the last day, so a
    # status an agent left doesn't keep reporting it.
    known =
      for arch <- Decision.archs(),
          model <- @provisioning_models,
          machine_type <- machine_types(arch),
          status <- @statuses,
          do: {arch, model, machine_type, status}

    seen = Enum.map(agents, &{&1.arch, &1.provisioning_model, &1.machine_type, &1.status})

    for {arch, model, machine_type, status} = key <- Enum.uniq(known ++ seen) do
      :telemetry.execute([:bob, :autoscaler, :agents], %{count: Map.get(counts, key, 0)}, %{
        arch: arch,
        provisioning_model: model,
        machine_type: machine_type,
        status: status
      })
    end

    blocked? = Decision.budget_blocked?(agents, Bob.Autoscaler.vcpu_hour_budget(), now)

    :telemetry.execute(
      [:bob, :autoscaler, :budget],
      %{blocked: if(blocked?, do: 1, else: 0)},
      %{}
    )

    :ok
  rescue
    # telemetry_poller drops a measurement for good once it raises, so a poll
    # while the Repo is unavailable is skipped; ArgumentError covers the repo
    # not yet being registered
    DBConnection.ConnectionError -> :ok
    ArgumentError -> :ok
  end

  defp machine_types(arch) do
    [Decision.size(arch, :small).machine_type, Decision.size(arch, :large).machine_type]
  end
end
