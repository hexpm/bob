defmodule Bob.Autoscaler.Decision do
  @moduledoc """
  The autoscaler's decisions, as pure functions of the queue, the agents and
  the time: which agents to create, whether an idle agent may retire, which
  running jobs lost their agent, how many vCPU-hours the agents used and when
  new agents skip Spot.
  """

  @archs ["amd64", "arm64"]

  @sizes %{
    {"amd64", :small} => %{machine_type: "c3d-highcpu-8", disk_size_gb: 50, weight: 20},
    {"amd64", :large} => %{machine_type: "c3d-highcpu-30", disk_size_gb: 150, weight: 75},
    {"arm64", :small} => %{machine_type: "n4a-highcpu-8", disk_size_gb: 50, weight: 20},
    {"arm64", :large} => %{machine_type: "n4a-highcpu-32", disk_size_gb: 150, weight: 80}
  }

  # Regions in the order creates try them, each with the zones that offer the
  # arch's machine types. c3d isn't in us-west1-b.
  @regions %{
    "amd64" => [
      {"us-central1", ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"]},
      {"us-east1", ["us-east1-b", "us-east1-c", "us-east1-d"]},
      {"us-west1", ["us-west1-a", "us-west1-c"]}
    ],
    "arm64" => [
      {"us-central1", ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"]},
      {"us-east1", ["us-east1-b", "us-east1-c", "us-east1-d"]},
      {"us-west1", ["us-west1-a", "us-west1-b", "us-west1-c"]}
    ]
  }

  @alive_statuses ["PROVISIONING", "STAGING", "RUNNING"]
  @running_statuses ["STAGING", "RUNNING"]
  @stopped_statuses ["TERMINATED", "STOPPED"]

  @max_creates_per_tick 4
  @retire_idle_seconds 30 * 60
  @reap_after_seconds 2 * 60
  @preemption_window_seconds 60 * 60
  @usage_window_seconds 24 * 60 * 60

  def archs(), do: @archs

  @doc "The machine type, boot disk size and `BOB_PARALLEL_JOBS` of a `:small` or `:large` agent."
  def size(arch, size), do: Map.fetch!(@sizes, {arch, size})

  @doc "The regions creates try for an arch, in order, as `{region, zones}`."
  def regions(arch), do: Map.fetch!(@regions, arch)

  @doc "The zones of every region of an arch."
  def zones(arch), do: Enum.flat_map(regions(arch), &elem(&1, 1))

  @doc "The region of a zone, `us-east1` for `us-east1-b`."
  def region(zone), do: zone |> String.split("-") |> Enum.take(2) |> Enum.join("-")

  def alive_statuses(), do: @alive_statuses
  def running_statuses(), do: @running_statuses
  def stopped_statuses(), do: @stopped_statuses

  @doc "The queue keys of an arch's build jobs."
  def build_keys(arch) do
    [
      {Bob.Job.BuildOTP, arch},
      {Bob.Job.BuildDockerErlang, arch},
      {Bob.Job.BuildDockerElixir, arch}
    ]
  end

  @doc "The `BOB_PARALLEL_JOBS` an agent of `machine_type` runs with, 0 for an unknown type."
  def weight(machine_type) do
    Enum.find_value(@sizes, 0, fn {_key, size} ->
      if size.machine_type == machine_type, do: size.weight
    end)
  end

  @doc "The vCPUs of a machine type, the number its name ends with."
  def vcpus(machine_type) do
    case Integer.parse(machine_type |> String.split("-") |> List.last()) do
      {vcpus, ""} -> vcpus
      _other -> 0
    end
  end

  @doc """
  Returns the agents to create as `{arch, :small | :large}`.

  `archs` maps each arch to `:queued_weight`, the summed weight of its queued
  build jobs, `:agent_weights`, the weight of each of its alive agents, and
  `:running_weight`, the weight of the jobs running on them. Options:

    * `:max_agents` - map of arch to the most agents it may have
    * `:budget_blocked?` - the vCPU-hour budget is used up, create nothing
    * `:manifest_queued?` - `DockerManifest` jobs are queued

  An arch with no agent gets a small one. Queued weight beyond the remaining
  capacity gets large agents, one per large weight. No arch goes over its
  `:max_agents` or gets more than #{@max_creates_per_tick} creates. Queued
  manifests with no agent of any arch get a small amd64 agent.
  """
  def scale_up(archs, opts) do
    if Keyword.fetch!(opts, :budget_blocked?) do
      []
    else
      max_agents = Keyword.fetch!(opts, :max_agents)

      creates =
        Enum.flat_map(@archs, fn arch ->
          arch_creates(arch, Map.fetch!(archs, arch), Map.get(max_agents, arch, 0))
        end)

      no_agents? = Enum.all?(@archs, &(Map.fetch!(archs, &1).agent_weights == []))
      amd64_planned? = Enum.any?(creates, &match?({"amd64", _size}, &1))

      if Keyword.fetch!(opts, :manifest_queued?) and no_agents? and not amd64_planned? and
           Map.get(max_agents, "amd64", 0) > 0 do
        creates ++ [{"amd64", :small}]
      else
        creates
      end
    end
  end

  defp arch_creates(arch, state, max_agents) do
    agents = length(state.agent_weights)
    slots = min(@max_creates_per_tick, max(max_agents - agents, 0))
    capacity = Enum.sum(state.agent_weights) - state.running_weight
    queued = state.queued_weight

    {small, capacity, slots} =
      if agents == 0 and queued > 0 and slots > 0 do
        {[{arch, :small}], capacity + size(arch, :small).weight, slots - 1}
      else
        {[], capacity, slots}
      end

    large_weight = size(arch, :large).weight

    large =
      if queued > capacity do
        min(div(queued - capacity + large_weight - 1, large_weight), slots)
      else
        0
      end

    small ++ List.duplicate({arch, :large}, large)
  end

  @doc """
  Decides whether an idle agent may retire: `{:grant, :version}` when it runs
  another commit than the master, `{:grant, :retired}` otherwise, or `:deny`.

  Nothing may be queued for its arch or running on the agent, and another
  agent of the arch must be
  alive, the agent idle for #{div(@retire_idle_seconds, 60)} minutes or its
  commit differ from the master's.
  """
  def retire(%{queued?: true}), do: :deny

  def retire(%{running?: true}), do: :deny

  def retire(%{version_differs?: true}), do: {:grant, :version}

  def retire(%{other_alive?: other_alive?, idle_seconds: idle_seconds}) do
    if other_alive? or idle_seconds >= @retire_idle_seconds do
      {:grant, :retired}
    else
      :deny
    end
  end

  @doc """
  Returns the ids of running jobs to requeue: their agent is a `bob-agent-`
  instance that isn't in `running_names`, and they started over
  #{div(@reap_after_seconds, 60)} minutes ago.

  `running_names` are the instances that may still run jobs: every listed
  one but those powered off. A stopping instance's agent requeues its own
  jobs as it shuts down, and requeueing them here too would let another agent
  claim a job that the shutdown then takes back.

  `jobs` are maps with `:id`, `:agent` and `:started_at`.
  """
  def reap(jobs, running_names, now) do
    cutoff = DateTime.add(now, -@reap_after_seconds, :second)
    running_names = MapSet.new(running_names)

    for %{id: id, agent: agent, started_at: started_at} <- jobs,
        is_binary(agent) and String.starts_with?(agent, "bob-agent-"),
        not MapSet.member?(running_names, agent),
        started_at != nil and DateTime.before?(started_at, cutoff),
        do: id
  end

  @doc """
  True when new agents of an arch skip Spot in a region: a preemption of the
  arch's agents in the region in the last hour came within an hour of an
  earlier one there, so it had 2 preemptions in an hour, and the hour after
  that preemption hasn't passed.

  `agents` are maps with `:arch`, `:zone` and `:preempted_at`.
  """
  def standard_only?(agents, arch, region, now) do
    preempted_at =
      for agent <- agents,
          agent.arch == arch and agent.preempted_at != nil and region(agent.zone) == region,
          do: agent.preempted_at

    preempted_at = Enum.sort(preempted_at, DateTime)
    since = DateTime.add(now, -@preemption_window_seconds, :second)

    preempted_at
    |> Enum.with_index()
    |> Enum.any?(fn {time, index} ->
      DateTime.after?(time, since) and
        Enum.any?(Enum.take(preempted_at, index), fn earlier ->
          DateTime.diff(time, earlier) <= @preemption_window_seconds
        end)
    end)
  end

  @doc """
  The vCPU-seconds agents ran in the 24 hours before `now`.

  `agents` are maps with `:machine_type` and the `:running_since` and
  `:running_until` of the time the agent was seen staging or running.
  """
  def vcpu_seconds(agents, now) do
    since = DateTime.add(now, -@usage_window_seconds, :second)

    agents
    |> Enum.filter(&(&1.running_since && &1.running_until))
    |> Enum.map(fn agent ->
      start = Enum.max([agent.running_since, since], DateTime)
      stop = Enum.min([agent.running_until, now], DateTime)
      vcpus(agent.machine_type) * max(DateTime.diff(stop, start), 0)
    end)
    |> Enum.sum()
  end

  @doc "True when agents ran more than `budget` vCPU-hours in the last 24 hours."
  def budget_blocked?(agents, budget, now) do
    vcpu_seconds(agents, now) > budget * 3600
  end
end
