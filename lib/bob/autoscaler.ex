defmodule Bob.Autoscaler do
  @moduledoc """
  Creates and deletes the Compute Engine build agents.

  Runs on the master, on one replica at a time: each tick takes a session
  advisory lock on a connection of its own, which is released when the tick
  ends or the connection drops. A tick lists the agent instances and:

    * records them in the `agents` table, with the vCPU time they ran
    * deletes the ones an agent left powered off, and deletes again the ones
      whose delete failed
    * requeues running jobs whose agent instance is gone or powered off
    * creates agents for the queued build jobs (see `Bob.Autoscaler.Decision`),
      once it has checked that it still holds the lock

  Agents run in us-central1, us-east1 and us-west1, which each have their own
  CPU quota and their own `bob-agent-<arch>` instance template. A create tries
  Spot in each region in that order, the region's zones in random order, then
  on-demand in each region in the same order when Spot stocked out or a
  region skipped it. A region where the arch had 2 Spot preemptions in an
  hour is skipped for Spot. Agents retire through
  `retire/5`, which the agents call once idle.

  Limits: `:autoscaler_max_agents` per arch, 0 by default, which creates
  nothing, and `:autoscaler_vcpu_hour_budget`, the vCPU-hours agents may run in
  24 hours before creates stop.
  """

  use GenServer
  import Ecto.Query
  require Logger

  alias Bob.Repo
  alias Bob.Autoscaler.{Agent, Decision}

  @interval 15_000
  @lock_key 4_771_004
  @retire_lock_key 4_771_005
  @agent_retention_seconds 25 * 60 * 60
  @delete_retry_seconds 5 * 60
  # The templates' scheduling.maxRunDuration.
  @max_run_seconds 24 * 60 * 60
  @max_run_slack_seconds 5 * 60

  def start_link([]) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init([]) do
    opts =
      Keyword.take(Repo.config(), [
        :hostname,
        :port,
        :username,
        :password,
        :database,
        :socket_options,
        :ssl
      ])

    {:ok, conn} = Postgrex.start_link(opts)
    schedule_tick()
    {:ok, %{conn: conn}}
  end

  @impl true
  def handle_info(:tick, state) do
    state =
      if lock(state.conn) do
        try do
          tick(state)
        after
          Postgrex.query!(state.conn, "SELECT pg_advisory_unlock($1)", [@lock_key])
        end
      else
        state
      end

    schedule_tick()
    {:noreply, state}
  end

  defp lock(conn) do
    %{rows: [[locked?]]} = Postgrex.query!(conn, "SELECT pg_try_advisory_lock($1)", [@lock_key])
    locked?
  end

  @doc false
  def lock_key(), do: @lock_key

  @doc false
  # Postgrex reconnects a dropped connection on its own, and the new session
  # doesn't hold the lock the old one took.
  def holds_lock?(conn) do
    %{rows: [[held?]]} =
      Postgrex.query!(
        conn,
        """
        SELECT EXISTS (
          SELECT 1 FROM pg_locks
          WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted
            AND classid = 0 AND objid = $1 AND objsubid = 1
        )
        """,
        [@lock_key]
      )

    held?
  end

  defp schedule_tick() do
    Process.send_after(self(), :tick, @interval)
  end

  defp tick(state) do
    run(DateTime.utc_now(), fn -> holds_lock?(state.conn) end)
    state
  end

  @doc """
  Runs one tick.

  `leader?` is called right before creating each agent, and the tick's
  remaining creates are skipped once it returns false.
  """
  def run(now \\ DateTime.utc_now(), leader? \\ fn -> true end) do
    case Bob.GCE.list_instances() do
      {:ok, instances} ->
        instances = Enum.filter(instances, &(&1.arch in Decision.archs()))
        agents = sync(instances, now)
        delete_pending(agents, now)
        running = running_jobs()
        reap(instances, running, now)
        scale_up(agents, running, now, leader?)
        prune(now)
        :telemetry.execute([:bob, :autoscaler, :tick], %{count: 1}, %{})
        :ok

      {:error, reason} ->
        Logger.warning(%{
          message: "Listing agent instances failed",
          event: "autoscaler.list_failed",
          reason: inspect(reason)
        })

        {:error, reason}
    end
  end

  defp sync(instances, now) do
    existing =
      Repo.all(from(a in Agent, where: is_nil(a.gone_at)))
      |> Map.new(&{&1.name, &1})

    agents = Enum.map(instances, &sync_instance(&1, Map.get(existing, &1.name), now))

    listed = MapSet.new(instances, & &1.name)

    for {name, agent} <- existing, not MapSet.member?(listed, name) do
      mark_gone(agent, now)
    end

    agents
  end

  defp sync_instance(instance, agent, now) do
    {running_since, running_until} =
      if instance.status in Decision.running_statuses() do
        since =
          (agent && agent.running_since) ||
            Enum.min([instance.created_at || now, now], DateTime)

        previous = (agent && agent.running_until) || since
        seconds = max(DateTime.diff(now, previous), 0)
        report_usage(instance, seconds)
        {since, now}
      else
        {agent && agent.running_since, agent && agent.running_until}
      end

    attrs = %{
      arch: instance.arch,
      zone: instance.zone,
      machine_type: instance.machine_type,
      provisioning_model: instance.provisioning_model,
      status: instance.status,
      running_since: running_since,
      running_until: running_until
    }

    case agent do
      nil ->
        # A name seen before and gone since starts over as a new agent.
        Repo.insert!(struct(Agent, Map.put(attrs, :name, instance.name)),
          on_conflict: {:replace_all_except, [:id, :inserted_at]},
          conflict_target: :name
        )

      agent ->
        Repo.update!(Ecto.Changeset.change(agent, attrs))
    end
  end

  defp report_usage(instance, seconds) do
    :telemetry.execute(
      [:bob, :autoscaler, :usage],
      %{vcpu_seconds: Decision.vcpus(instance.machine_type) * seconds},
      %{
        arch: instance.arch,
        provisioning_model: instance.provisioning_model,
        machine_type: instance.machine_type
      }
    )
  end

  # An agent that leaves the list without the master deleting it was taken
  # by Compute Engine; for a Spot VM that is a preemption, unless it had run
  # for the template's maximum run duration, give or take the slack.
  defp mark_gone(agent, now) do
    Repo.update_all(from(a in Agent, where: a.id == ^agent.id), set: [gone_at: now])
    max_run_since = DateTime.add(now, -(@max_run_seconds - @max_run_slack_seconds), :second)

    {preempted, _} =
      Repo.update_all(
        from(a in Agent,
          where:
            a.id == ^agent.id and is_nil(a.deleted_at) and a.provisioning_model == "SPOT" and
              not is_nil(a.running_since) and a.running_since > ^max_run_since
        ),
        set: [preempted_at: now]
      )

    if preempted == 1 do
      Logger.info(%{
        message: "Agent preempted",
        event: "autoscaler.preempted",
        agent: agent.name,
        arch: agent.arch
      })

      :telemetry.execute([:bob, :autoscaler, :preemption], %{count: 1}, %{
        arch: agent.arch,
        machine_type: agent.machine_type
      })
    end
  end

  # Deletes the listed instances an agent left powered off, and deletes again
  # the ones still listed #{div(@delete_retry_seconds, 60)} minutes after the
  # master deleted them, whose delete operation failed. The grace period keeps
  # a delete that is still in progress from being issued again.
  defp delete_pending(agents, now) do
    retry_before = DateTime.add(now, -@delete_retry_seconds, :second)

    for agent <- agents,
        (agent.status in Decision.stopped_statuses() and is_nil(agent.deleted_at)) or
          (agent.deleted_at != nil and DateTime.before?(agent.deleted_at, retry_before)) do
      case Bob.GCE.delete_instance(agent.zone, agent.name) do
        :ok ->
          Repo.update_all(from(a in Agent, where: a.id == ^agent.id), set: [deleted_at: now])
          if is_nil(agent.deleted_at), do: report_delete(agent, "stopped")

        {:error, reason} ->
          log_delete_failed(agent, reason)
      end
    end
  end

  defp log_delete_failed(agent, reason) do
    Logger.warning(%{
      message: "Deleting agent failed",
      event: "autoscaler.delete_failed",
      agent: agent.name,
      reason: inspect(reason)
    })
  end

  defp report_delete(agent, reason) do
    Logger.info(%{
      message: "Agent deleted",
      event: "autoscaler.deleted",
      agent: agent.name,
      arch: agent.arch,
      reason: reason
    })

    :telemetry.execute([:bob, :autoscaler, :delete], %{count: 1}, %{
      arch: agent.arch,
      reason: reason
    })
  end

  defp running_jobs() do
    Repo.all(
      from(j in Bob.Queue.Job,
        where: j.state == "running",
        select: %{id: j.id, module_key: j.module_key, agent: j.agent, started_at: j.started_at}
      )
    )
  end

  defp reap(instances, running, now) do
    running_names =
      for instance <- instances,
          instance.status not in Decision.stopped_statuses(),
          do: instance.name

    jobs = Map.new(running, &{&1.id, &1})

    for id <- Decision.reap(running, running_names, now) do
      %{agent: agent, started_at: started_at} = Map.fetch!(jobs, id)

      Logger.info(%{
        message: "Requeueing job of a missing agent",
        event: "autoscaler.reaped",
        agent: agent,
        job_id: id
      })

      # The job may have been requeued and claimed by another agent since it
      # was read, so it is requeued only if this run is still the one going.
      Bob.Queue.requeue(id, agent: agent, started_at: started_at)
      :telemetry.execute([:bob, :autoscaler, :reap], %{count: 1}, %{arch: agent_arch(agent)})
    end
  end

  # Agent names are bob-agent-<arch>-<suffix>.
  defp agent_arch(name) do
    name |> String.split("-") |> Enum.at(2)
  end

  defp scale_up(agents, running, now, leader?) do
    alive =
      Enum.filter(agents, &(&1.status in Decision.alive_statuses() and is_nil(&1.deleted_at)))

    sizes = Map.new(Bob.Queue.queue_sizes())

    archs =
      Map.new(Decision.archs(), fn arch ->
        arch_alive = Enum.filter(alive, &(&1.arch == arch))
        names = MapSet.new(arch_alive, & &1.name)

        # Build jobs share an agent's weight; DockerManifest has a budget of
        # its own.
        running_weight =
          running
          |> Enum.filter(&(MapSet.member?(names, &1.agent) and shared?(&1.module_key)))
          |> Enum.map(&job_weight(&1.module_key))
          |> Enum.sum()

        queued_weight =
          arch
          |> Decision.build_keys()
          |> Enum.map(&(Map.get(sizes, &1, 0) * job_weight(&1)))
          |> Enum.sum()

        {arch,
         %{
           queued_weight: queued_weight,
           agent_weights: Enum.map(arch_alive, &Decision.weight(&1.machine_type)),
           running_weight: running_weight
         }}
      end)

    history = Repo.all(Agent)

    creates =
      Decision.scale_up(archs,
        max_agents: max_agents(),
        budget_blocked?: Decision.budget_blocked?(history, vcpu_hour_budget(), now),
        manifest_queued?: Map.get(sizes, Bob.Job.DockerManifest, 0) > 0
      )

    result =
      creates
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce_while(:ok, fn {arch, sizes}, :ok ->
        case create_arch(arch, sizes, history, now, leader?) do
          :ok -> {:cont, :ok}
          :lock_lost -> {:halt, :lock_lost}
        end
      end)

    if result == :lock_lost do
      Logger.warning(%{
        message: "Skipping agent creates after losing the autoscaler lock",
        event: "autoscaler.lock_lost"
      })
    end
  end

  defp job_weight({module, _key}), do: job_weight(module)

  defp job_weight(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :weight, 0) do
      module.weight()
    else
      0
    end
  end

  defp shared?({module, _key}), do: shared?(module)

  defp shared?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :concurrency, 0) and
      module.concurrency() == :shared
  end

  defp prune(now) do
    cutoff = DateTime.add(now, -@agent_retention_seconds, :second)
    Repo.delete_all(from(a in Agent, where: a.gone_at < ^cutoff))
  end

  # A template is replaced, and briefly missing, whenever its startup script
  # or config changes, so a region whose template can't be read is left out
  # of the arch's creates until the next tick. Inserts can take minutes, so
  # the lock is checked before each one, and the first check that fails ends
  # the tick's creates.
  defp create_arch(arch, sizes, history, now, leader?) do
    regions =
      Enum.flat_map(Decision.regions(arch), fn {region, zones} ->
        case template(arch, region) do
          nil ->
            []

          template ->
            spot? = not Decision.standard_only?(history, arch, region, now)
            [%{region: region, zones: zones, template: template, spot?: spot?}]
        end
      end)

    if regions == [] do
      :ok
    else
      Enum.reduce_while(sizes, :ok, fn size, :ok ->
        case create(arch, size, regions, leader?) do
          :ok -> {:cont, :ok}
          :lock_lost -> {:halt, :lock_lost}
        end
      end)
    end
  end

  defp template(arch, region) do
    case Bob.GCE.get_instance_template(region, "bob-agent-#{arch}") do
      {:ok, template} ->
        template

      {:error, reason} ->
        Logger.warning(%{
          message: "Reading agent instance template failed",
          event: "autoscaler.template_failed",
          template: "bob-agent-#{arch}",
          region: region,
          reason: inspect(reason)
        })

        :telemetry.execute([:bob, :autoscaler, :template_error], %{count: 1}, %{arch: arch})
        nil
    end
  end

  defp create(arch, size, regions, leader?) do
    create = %{arch: arch, size: size, name: "bob-agent-#{arch}-#{suffix()}", leader?: leader?}

    {spot_regions, skipped} = Enum.split_with(regions, & &1.spot?)

    result =
      with {:failed, seen} <- create_in_regions("SPOT", spot_regions, create, []) do
        # On-demand uses the same regional quota as Spot, so only a stockout
        # or a region that skipped Spot gives it a chance.
        cond do
          "stockout" in seen ->
            report_spot_fallback(arch, "stockout")
            create_in_regions("STANDARD", regions, create, seen)

          skipped != [] ->
            report_spot_fallback(arch, "preemptions")
            create_in_regions("STANDARD", regions, create, seen)

          true ->
            {:failed, seen}
        end
      end

    case result do
      {:ok, _model, _region} ->
        :ok

      # The instance may exist, so this isn't a create that got no VM.
      :unknown ->
        :ok

      :lock_lost ->
        :lock_lost

      {:failed, seen} ->
        report_create_failure(arch, worst(seen))
        :ok
    end
  end

  # An error needs the configuration or permissions fixed and a quota needs
  # raising, while a stockout passes, so the failure carries the worst one.
  defp worst(seen) do
    Enum.find(["error", "quota"], "stockout", &(&1 in seen))
  end

  defp create_in_regions(model, regions, create, seen) do
    Enum.reduce_while(regions, {:failed, seen}, fn region, {:failed, seen} ->
      case create_in_zones(model, region, create) do
        :ok -> {:halt, {:ok, model, region}}
        :unknown -> {:halt, :unknown}
        :lock_lost -> {:halt, :lock_lost}
        {:failed, region_seen} -> {:cont, {:failed, region_seen ++ seen}}
      end
    end)
  end

  # Returns :ok, :lock_lost, or {:failed, results} with the result of each
  # zone tried.
  # Quota is regional, so the region's other zones aren't tried after it. A
  # failure that leaves it unknown whether the instance was created returns
  # :unknown, since the next zone would get the same name; the next tick's
  # list shows the outcome.
  defp create_in_zones(model, region, create) do
    Enum.reduce_while(Enum.shuffle(region.zones), {:failed, []}, fn zone, {:failed, seen} ->
      if create.leader?.() do
        insert(model, region, zone, create, seen)
      else
        {:halt, :lock_lost}
      end
    end)
  end

  defp insert(model, region, zone, create, seen) do
    body = instance_body(region.template, create.arch, create.size, zone, model, create.name)

    case Bob.GCE.create_instance(zone, "bob-agent-#{create.arch}", body) do
      :ok ->
        Logger.info(%{
          message: "Agent created",
          event: "autoscaler.created",
          agent: create.name,
          arch: create.arch,
          size: create.size,
          zone: zone,
          provisioning_model: model
        })

        report_create(create.arch, model, zone, "ok")
        {:halt, :ok}

      {:error, :stockout} ->
        report_create(create.arch, model, zone, "stockout")
        {:cont, {:failed, ["stockout" | seen]}}

      {:error, :quota} ->
        report_create(create.arch, model, zone, "quota")
        log_create_failed(create, zone, model, :quota)
        {:halt, {:failed, ["quota" | seen]}}

      {:error, {:rejected, _detail} = reason} ->
        report_create(create.arch, model, zone, "error")
        log_create_failed(create, zone, model, reason)
        {:cont, {:failed, ["error" | seen]}}

      {:error, reason} ->
        report_create(create.arch, model, zone, "error")
        log_create_failed(create, zone, model, reason)
        {:halt, :unknown}
    end
  end

  defp report_create_failure(arch, reason) do
    Logger.warning(%{
      message: "No agent created in any region",
      event: "autoscaler.create_exhausted",
      arch: arch,
      reason: reason
    })

    :telemetry.execute([:bob, :autoscaler, :create_failure], %{count: 1}, %{
      arch: arch,
      reason: reason
    })
  end

  defp log_create_failed(create, zone, model, reason) do
    Logger.warning(%{
      message: "Creating agent failed",
      event: "autoscaler.create_failed",
      agent: create.name,
      zone: zone,
      provisioning_model: model,
      reason: inspect(reason)
    })
  end

  defp report_create(arch, model, zone, result) do
    :telemetry.execute([:bob, :autoscaler, :create], %{count: 1}, %{
      arch: arch,
      provisioning_model: model,
      zone: zone,
      result: result
    })
  end

  defp report_spot_fallback(arch, reason) do
    :telemetry.execute([:bob, :autoscaler, :spot_fallback], %{count: 1}, %{
      arch: arch,
      reason: reason
    })
  end

  @doc """
  The `instances.insert` body for an agent created from the instance
  template's `properties`.

  Overriding a list in the request replaces the template's, so the disks,
  labels and metadata items start from the template's and change only the
  boot disk size, the `bob-agent` label and the `bob-image`, `bob-arch` and
  `bob-parallel-jobs` metadata.
  """
  def instance_body(template, arch, size, zone, model, name) do
    size = Decision.size(arch, size)

    metadata = %{
      "bob-image" => "gcr.io/hexpm-prod/bob:#{git_sha()}",
      "bob-arch" => arch,
      "bob-parallel-jobs" => Integer.to_string(size.weight)
    }

    items =
      (get_in(template, ["metadata", "items"]) || [])
      |> Enum.reject(&Map.has_key?(metadata, &1["key"]))
      |> Enum.concat(Enum.map(metadata, fn {key, value} -> %{"key" => key, "value" => value} end))

    %{
      "name" => name,
      "machineType" => "zones/#{zone}/machineTypes/#{size.machine_type}",
      "disks" => Enum.map(template["disks"] || [], &disk(&1, zone, size.disk_size_gb)),
      "scheduling" => Map.merge(template["scheduling"] || %{}, scheduling(model)),
      "labels" => Map.put(template["labels"] || %{}, "bob-agent", arch),
      "metadata" => %{"items" => items}
    }
  end

  # An instance template names the disk type, an instance takes its zonal
  # path.
  defp disk(disk, zone, size_gb) do
    params = Map.get(disk, "initializeParams", %{})

    params =
      case params["diskType"] do
        nil ->
          params

        type ->
          Map.put(
            params,
            "diskType",
            "zones/#{zone}/diskTypes/#{List.last(String.split(type, "/"))}"
          )
      end

    params =
      if disk["boot"], do: Map.put(params, "diskSizeGb", Integer.to_string(size_gb)), else: params

    Map.put(disk, "initializeParams", params)
  end

  # Templates carry `preemptible: false`, so it is set for both models, the
  # way gcloud sets `preemptible: true` with `automaticRestart: false` for
  # Spot. The template's termination action and maximum run duration stay.
  defp scheduling("SPOT") do
    %{
      "provisioningModel" => "SPOT",
      "preemptible" => true,
      "automaticRestart" => false,
      "onHostMaintenance" => "TERMINATE"
    }
  end

  defp scheduling("STANDARD"), do: %{"provisioningModel" => "STANDARD", "preemptible" => false}

  defp suffix() do
    6
    |> :crypto.strong_rand_bytes()
    |> Base.encode32(case: :lower, padding: false)
    |> binary_part(0, 8)
  end

  @doc """
  Decides whether the agent instance `name` may retire, and deletes it when
  it may. Returns true when it was granted, now or before.

  Decisions for an arch are serialized, and a grant is recorded before the
  lock is released, so two idle agents can't each retire on the strength of
  the other. The instance is deleted after that; a failed delete is retried
  by the tick while the instance is still listed.
  """
  def retire(name, arch, idle_since, git_sha, now \\ DateTime.utc_now()) do
    {:ok, decision} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1, hashtext($2))", [@retire_lock_key, arch])
        agents = Repo.all(from(a in Agent, where: a.arch == ^arch and is_nil(a.gone_at)))

        case Enum.find(agents, &(&1.name == name)) do
          nil ->
            :deny

          %Agent{deleted_at: %DateTime{}} ->
            :granted

          agent ->
            other_alive? =
              Enum.any?(agents, fn other ->
                other.name != name and other.status in Decision.alive_statuses() and
                  is_nil(other.deleted_at)
              end)

            master_sha = git_sha()

            decision =
              Decision.retire(%{
                queued?: queued?(arch),
                running?: running?(name),
                other_alive?: other_alive?,
                idle_seconds: DateTime.to_unix(now) - idle_since,
                version_differs?: master_sha != nil and git_sha != master_sha
              })

            with {:grant, reason} <- decision do
              Repo.update_all(from(a in Agent, where: a.id == ^agent.id), set: [deleted_at: now])
              {:grant, agent, reason}
            end
        end
      end)

    case decision do
      {:grant, agent, reason} ->
        report_delete(agent, Atom.to_string(reason))

        case Bob.GCE.delete_instance(agent.zone, agent.name) do
          :ok -> :ok
          {:error, reason} -> log_delete_failed(agent, reason)
        end

        true

      :granted ->
        true

      :deny ->
        false
    end
  end

  defp running?(name) do
    Repo.exists?(from(j in Bob.Queue.Job, where: j.state == "running" and j.agent == ^name))
  end

  @doc "True when the agent `name` was granted retirement or deleted by the master."
  def retired?(name) do
    Repo.exists?(from(a in Agent, where: a.name == ^name and not is_nil(a.deleted_at)))
  end

  defp queued?(arch) do
    keys = Decision.build_keys(arch)
    Enum.any?(Bob.Queue.queue_sizes(), fn {key, count} -> key in keys and count > 0 end)
  end

  defp max_agents() do
    # Without its own commit the master can't name the image agents run.
    if git_sha() do
      Application.get_env(:bob, :autoscaler_max_agents, %{})
    else
      %{}
    end
  end

  def vcpu_hour_budget(), do: Application.get_env(:bob, :autoscaler_vcpu_hour_budget, 800)

  defp git_sha(), do: Application.get_env(:bob, :git_sha)
end
