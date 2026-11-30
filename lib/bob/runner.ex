defmodule Bob.Runner do
  # The shutdown timeout must leave terminate/2 room to requeue every in-flight
  # job; agents do that over HTTP to the master.
  use GenServer, shutdown: 15_000
  require Logger

  @local_timeout 1_000
  @remote_timeout 60_000

  # Ephemeral agents (BOB_AGENT_EPHEMERAL) ask the master to retire them once
  # they have been idle this long. Bob.MasterTimeout stops their VM when the
  # master stops answering.
  @retire_after_idle 5 * 60

  # A build that hangs (e.g. a wedged `docker build`) blocks its task forever and
  # keeps counting its weight against the shared budget, so the agent stops
  # pulling new builds. Reap a task that outlives its job's timeout so the slot
  # is freed and the job is reported failed.

  def start_link([]) do
    GenServer.start_link(__MODULE__, new_state(), name: __MODULE__)
  end

  # The master owns the Postgres-backed queue and runs jobs from it. Agents have
  # no Bob.Repo and only pull work from the master over HTTP, so they must never
  # touch the local queue. Dispatch every poll on the node's role.
  def init(state) do
    # Trap exits so terminate/2 runs on shutdown and a crashing task does not
    # take the runner (and its bookkeeping of the other running jobs) with it.
    Process.flag(:trap_exit, true)

    if Application.get_env(:bob, :master?) do
      Process.send_after(self(), :local_timeout, 0)
    else
      Process.send_after(self(), :remote_timeout, 0)
    end

    {:ok, state}
  end

  def run(key, args) do
    GenServer.call(__MODULE__, {:run, key, args})
  end

  def state() do
    GenServer.call(__MODULE__, :state)
  end

  def handle_call({:run, key, args}, _from, state) do
    state = start_job(nil, key, args, state)
    {:reply, :ok, state}
  end

  def handle_call(:state, _from, state) do
    {:reply, state, state}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    {key, args, job_id, _pid, timer} = Map.fetch!(state.tasks, ref)
    Process.cancel_timer(timer)

    case result do
      :ok ->
        if job_id, do: Bob.RemoteQueue.success(job_id)

      {:error, exception, stacktrace} ->
        if job_id, do: Bob.RemoteQueue.failure(job_id)
        Bob.log_error(key, args, exception, stacktrace)
    end

    state = update_in(state.tasks, &Map.delete(&1, ref))
    state = mark_active(state, key)
    state = start_any_jobs(state)
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, :normal}, state) do
    {:noreply, state}
  end

  # run_task only rescues exceptions; a throw/exit kills the task without a
  # result message, so the abnormal :DOWN is where that job gets accounted for.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {{key, args, job_id, _pid, timer}, tasks} ->
        Process.cancel_timer(timer)
        if job_id, do: Bob.RemoteQueue.failure(job_id)

        Logger.error(%{
          message: "Job crashed",
          event: "job.crashed",
          job: inspect(key),
          job_args: inspect(args),
          reason: inspect(reason)
        })

        :telemetry.execute([:bob, :job, :crash], %{count: 1}, %{key: key})
        state = mark_active(%{state | tasks: tasks}, key)
        state = start_any_jobs(state)
        {:noreply, state}
    end
  end

  # A task still running past its timeout is wedged (e.g. a hung `docker build`).
  # Kill it so it stops leaking its weight, fail the job, and pull fresh work.
  # The kill triggers an abnormal :DOWN, but the row is already gone so that
  # clause no-ops.
  def handle_info({:job_timeout, ref}, state) do
    case Map.pop(state.tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {{key, args, job_id, pid, _timer}, tasks} ->
        Task.Supervisor.terminate_child(Bob.Tasks, pid)
        if job_id, do: Bob.RemoteQueue.failure(job_id)

        Logger.error(%{
          message: "Job timed out",
          event: "job.timed_out",
          job: inspect(key),
          job_args: inspect(args)
        })

        :telemetry.execute([:bob, :job, :timeout], %{count: 1}, %{key: key})
        state = mark_active(%{state | tasks: tasks}, key)
        state = start_any_jobs(state)
        {:noreply, state}
    end
  end

  # Tasks are linked and exits are trapped; the :DOWN clauses above do the
  # bookkeeping for both normal and abnormal task ends.
  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  def handle_info(:local_timeout, state) do
    state = start_local_jobs(state)
    Process.send_after(self(), :local_timeout, @local_timeout)
    {:noreply, state}
  end

  def handle_info(:remote_timeout, state) do
    state =
      state
      |> start_remote_jobs()
      |> maybe_retire()

    Process.send_after(self(), :remote_timeout, @remote_timeout)
    {:noreply, state}
  end

  # Hackney leaking messages
  def handle_info(_, state) do
    {:noreply, state}
  end

  defp run_task(key, args) do
    start = System.monotonic_time()

    try do
      run_task_fun(key, args)
      duration = System.monotonic_time() - start
      time = System.convert_time_unit(duration, :native, :microsecond)

      Logger.info(%{
        message: "Job completed",
        event: "job.completed",
        job: inspect(key),
        job_args: inspect(args),
        duration_us: time
      })

      :telemetry.execute([:bob, :job, :stop], %{duration: duration}, %{key: key, result: "ok"})
      :ok
    rescue
      exception ->
        duration = System.monotonic_time() - start

        :telemetry.execute([:bob, :job, :stop], %{duration: duration}, %{
          key: key,
          result: "error"
        })

        {:error, exception, __STACKTRACE__}
    end
  end

  defp run_task_fun({module, key}, args), do: apply(module, :run, [key | args])
  defp run_task_fun(module, args), do: apply(module, :run, args)

  defp apply_task({module, _key}, fun, args), do: apply(module, fun, args)
  defp apply_task(module, fun, args), do: apply(module, fun, args)

  defp start_any_jobs(state) do
    if Application.get_env(:bob, :master?) do
      start_local_jobs(state)
    else
      start_remote_jobs(state)
    end
  end

  defp start_local_jobs(state) do
    Bob.RemoteQueue.local_queue(Application.get_env(:bob, :parallel_jobs), current_weight(state))
    |> start_all(state)
  end

  # A retired agent claims no more jobs; the master deletes its VM.
  defp start_remote_jobs(%{retired?: true} = state) do
    state
  end

  defp start_remote_jobs(state) do
    max_weight = Application.get_env(:bob, :parallel_jobs)

    case Bob.RemoteQueue.remote_queue(max_weight, current_weight(state)) do
      {:ok, jobs} ->
        Bob.MasterTimeout.contact()
        start_all(jobs, state)

      :error ->
        state
    end
  end

  defp start_all(jobs, state) do
    Enum.reduce(jobs, state, fn {id, module, args}, state ->
      start_job(id, module, args, state)
    end)
  end

  defp maybe_retire(state) do
    if ephemeral?() and not state.retired? and idle?(state) and
         now() - state.idle_since >= @retire_after_idle do
      case Bob.RemoteQueue.retire(state.idle_since) do
        {:ok, true} ->
          Bob.MasterTimeout.contact()

          Logger.info(%{
            message: "Agent retired",
            event: "agent.retired",
            idle_since: state.idle_since
          })

          %{state | retired?: true}

        {:ok, false} ->
          Bob.MasterTimeout.contact()
          state

        :error ->
          state
      end
    else
      state
    end
  end

  defp ephemeral?() do
    Application.get_env(:bob, :agent_ephemeral?)
  end

  defp idle?(state) do
    not Enum.any?(state.tasks, fn {_ref, {key, _args, _id, _pid, _timer}} -> activity?(key) end)
  end

  # Bob.Job.Clean runs hourly on every agent and keeps no agent busy.
  defp activity?(Bob.Job.Clean), do: false
  defp activity?(_key), do: true

  defp mark_active(state, key) do
    if activity?(key), do: Map.put(state, :idle_since, now()), else: state
  end

  defp now() do
    System.os_time(:second)
  end

  def terminate(_reason, state) do
    Enum.each(state.tasks, fn {_ref, {key, args, job_id, pid, _timer}} ->
      # Kill the task before requeueing so a straggler completion report can't
      # finish a row that another node may have re-claimed by then.
      Task.Supervisor.terminate_child(Bob.Tasks, pid)

      if job_id do
        Logger.info(%{
          message: "Job requeued on shutdown",
          event: "job.shutdown_requeue",
          job: inspect(key),
          job_args: inspect(args)
        })

        Bob.RemoteQueue.requeue(job_id)
      end
    end)
  end

  defp current_weight(state) do
    Enum.reduce(state.tasks, %{}, fn {_ref, {module, _args, _id, _pid, _timer}}, weights ->
      concurrency_key = apply_task(module, :concurrency, [])
      weight = apply_task(module, :weight, [])
      Map.update(weights, concurrency_key, weight, &(&1 + weight))
    end)
  end

  defp start_job(id, key, args, state) do
    Logger.info(%{
      message: "Job started",
      event: "job.started",
      job: inspect(key),
      job_args: inspect(args)
    })

    task = Task.Supervisor.async(Bob.Tasks, fn -> run_task(key, args) end)
    timer = Process.send_after(self(), {:job_timeout, task.ref}, Bob.Job.timeout(key))
    state = mark_active(state, key)
    put_in(state.tasks[task.ref], {key, args, id, task.pid, timer})
  end

  # `idle_since` is the unix time the agent last had a build task running or
  # claimed a job.
  defp new_state() do
    %{tasks: %{}, idle_since: now(), retired?: false}
  end
end
