defmodule Bob.RunnerTest do
  # async: false — these tests start a named Bob.Runner and the agent block stops
  # the shared Bob.Repo, so they must not run alongside anything else.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  defmodule QuietJob do
    def run(), do: :ok
    def priority(), do: 1
    def weight(), do: 1
    def concurrency(), do: :shared
  end

  defmodule GatedJob do
    def run() do
      receive do
        :go -> :ok
      end
    end

    def priority(), do: 1
    def weight(), do: 1
    def concurrency(), do: :shared
  end

  defmodule BlockingJob do
    def run(), do: Process.sleep(:infinity)
    def priority(), do: 1
    def weight(), do: 1
    def concurrency(), do: :shared
  end

  # The test process is the runner's parent and the runner traps exits, so it
  # runs terminate/2 and exits when the test process does. terminate/2 requeues
  # in-flight jobs through the repo. on_exit callbacks run last registered first:
  # this one, registered in the test body, waits for the runner to exit before a
  # setup's on_exit stops the sandbox owner. The wait also frees the registered
  # name for the next test's start_link.
  defp start_runner() do
    {:ok, runner} = Bob.Runner.start_link([])

    on_exit(fn ->
      ref = Process.monitor(runner)

      receive do
        {:DOWN, ^ref, :process, ^runner, _reason} -> :ok
      after
        5_000 -> raise "the runner outlived the test that started it"
      end
    end)

    runner
  end

  describe "master node" do
    setup do
      owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Bob.Repo, shared: true)
      on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

      previous = Application.get_env(:bob, :local_jobs)
      Application.put_env(:bob, :local_jobs, [QuietJob])
      on_exit(fn -> Application.put_env(:bob, :local_jobs, previous) end)

      :ok
    end

    test "claims a queued job from the local (repo-backed) queue" do
      Bob.Queue.add(QuietJob, [])

      runner = start_runner()
      send(runner, :local_timeout)
      # Flush the mailbox so the :local_timeout tick has been processed.
      :sys.get_state(runner)

      assert Bob.Queue.start(QuietJob) == :error
    end

    test "shutdown requeues in-flight jobs" do
      # The runner exits with :shutdown, which would propagate over the
      # start_link link and kill the test.
      Process.flag(:trap_exit, true)

      previous = Application.get_env(:bob, :local_jobs)
      Application.put_env(:bob, :local_jobs, [BlockingJob])
      on_exit(fn -> Application.put_env(:bob, :local_jobs, previous) end)

      Bob.Queue.add(BlockingJob, [])

      runner = start_runner()
      send(runner, :local_timeout)
      :sys.get_state(runner)

      # The job is claimed and its task is blocked inside run/0.
      assert Bob.Queue.start(BlockingJob) == :error
      [%{state: "running"} = job] = Bob.Queue.running()

      :ok = GenServer.stop(runner, :shutdown)

      assert Bob.Repo.get!(Bob.Queue.Job, job.id).state == "queued"
    end

    test "shutdown kills the in-flight task before requeueing" do
      task = Task.Supervisor.async_nolink(Bob.Tasks, fn -> Process.sleep(:infinity) end)

      Bob.Queue.add(QuietJob, [:terminate_test])
      {:ok, {id, [:terminate_test]}} = Bob.Queue.start(QuietJob)

      timer = Process.send_after(self(), :noop, 100_000)

      state = %{
        tasks: %{task.ref => {QuietJob, [:terminate_test], {:local, id}, task.pid, timer}}
      }

      Bob.Runner.terminate(:shutdown, state)

      refute Process.alive?(task.pid)
      assert Bob.Repo.get!(Bob.Queue.Job, id).state == "queued"
    end

    test "an abnormal task exit marks the job failed" do
      Bob.Queue.add(QuietJob, [:down_test])
      {:ok, {id, [:down_test]}} = Bob.Queue.start(QuietJob)

      ref = make_ref()
      timer = Process.send_after(self(), :noop, 100_000)
      state = %{tasks: %{ref => {QuietJob, [:down_test], {:local, id}, self(), timer}}}

      {{:noreply, new_state}, log} =
        with_log(fn ->
          Bob.Runner.handle_info({:DOWN, ref, :process, self(), :killed}, state)
        end)

      assert log =~ "Job crashed"
      assert log =~ ~s(reason: ":killed")
      assert log =~ ~s(job_args: "[:down_test]")
      assert new_state.tasks == %{}
      assert Bob.Repo.get!(Bob.Queue.Job, id).state == "failed"
    end

    test "a task that outlives its timeout is killed and the job failed" do
      task = Task.Supervisor.async_nolink(Bob.Tasks, fn -> Process.sleep(:infinity) end)

      Bob.Queue.add(QuietJob, [:timeout_test])
      {:ok, {id, [:timeout_test]}} = Bob.Queue.start(QuietJob)

      timer = Process.send_after(self(), :noop, 100_000)
      state = %{tasks: %{task.ref => {QuietJob, [:timeout_test], {:local, id}, task.pid, timer}}}

      {{:noreply, new_state}, log} =
        with_log(fn -> Bob.Runner.handle_info({:job_timeout, task.ref}, state) end)

      assert log =~ "Job timed out"
      assert log =~ ~s(job_args: "[:timeout_test]")
      refute Process.alive?(task.pid)
      assert new_state.tasks == %{}
      assert Bob.Repo.get!(Bob.Queue.Job, id).state == "failed"
    end
  end

  describe "agent node (no repo)" do
    setup do
      previous = %{
        master?: Application.get_env(:bob, :master?),
        local_jobs: Application.get_env(:bob, :local_jobs),
        remote_jobs: Application.get_env(:bob, :remote_jobs)
      }

      # Mimic an agent: Bob.Repo is never started there, so take it down here. A
      # non-empty local_jobs makes the regression observable — the old code polled
      # the local queue, which would reach the stopped repo and crash.
      :ok = Supervisor.terminate_child(Bob.Supervisor, Bob.Repo)
      Application.put_env(:bob, :master?, false)
      Application.put_env(:bob, :local_jobs, [QuietJob])
      Application.put_env(:bob, :remote_jobs, [])

      on_exit(fn ->
        {:ok, _} = Supervisor.restart_child(Bob.Supervisor, Bob.Repo)
        Ecto.Adapters.SQL.Sandbox.mode(Bob.Repo, :manual)
        Application.put_env(:bob, :master?, previous.master?)
        Application.put_env(:bob, :local_jobs, previous.local_jobs)
        Application.put_env(:bob, :remote_jobs, previous.remote_jobs)
      end)

      :ok
    end

    test "the database really is unavailable (test premise)" do
      assert_raise RuntimeError, ~r/could not lookup Ecto repo/, fn ->
        Bob.Queue.queue_sizes()
      end
    end

    test "polls for work on startup without touching the database" do
      Process.flag(:trap_exit, true)

      runner = start_runner()

      # init/1 drives the agent poll loop. With the regression it also polled the
      # local queue, crashing on the stopped repo and exiting the linked runner.
      refute_receive {:EXIT, ^runner, _reason}, 200
      assert Process.alive?(runner)
    end

    test "re-polls after a job completes without touching the database" do
      Process.flag(:trap_exit, true)

      runner = start_runner()
      assert Bob.Runner.run(QuietJob, []) == :ok

      # Completing a job triggers another poll; on an agent that must stay off the
      # local (repo-backed) queue.
      refute_receive {:EXIT, ^runner, _reason}, 300
      assert Process.alive?(runner)
    end
  end

  describe "ephemeral agent" do
    setup do
      env = %{
        master?: false,
        remote_jobs: [QuietJob],
        agent_name: "agent-1",
        agent_arch: "amd64",
        agent_ephemeral?: true
      }

      previous = Map.new(env, fn {key, _value} -> {key, Application.get_env(:bob, key)} end)
      Enum.each(env, fn {key, value} -> Application.put_env(:bob, key, value) end)

      on_exit(fn ->
        Enum.each(previous, fn {key, value} -> Application.put_env(:bob, key, value) end)
      end)

      %{master: Bob.FakeMaster.start()}
    end

    # Starts the runner and waits for the poll init/1 schedules to finish.
    defp start_polled_runner() do
      runner = start_runner()
      assert_receive {:master, "/api/queue/start", _body}
      :sys.get_state(runner)
      runner
    end

    defp poll(runner) do
      send(runner, :remote_timeout)
      :sys.get_state(runner)
    end

    defp rewind(pid, field, seconds) do
      :sys.replace_state(pid, fn state -> Map.update!(state, field, &(&1 - seconds)) end)
    end

    defp start_master_timeout() do
      test = self()
      start_supervised!({Bob.MasterTimeout, stop: &send(test, {:stop, &1})})
    end

    defp check(master_timeout) do
      send(master_timeout, :check)
      :sys.get_state(master_timeout)
    end

    defp put_task(runner, key) do
      task = Task.Supervisor.async_nolink(Bob.Tasks, fn -> Process.sleep(:infinity) end)
      timer = Process.send_after(self(), :noop, 100_000)

      :sys.replace_state(runner, fn state ->
        put_in(state.tasks[task.ref], {key, [], nil, task.pid, timer})
      end)

      task
    end

    test "asks the master to retire after 5 idle minutes" do
      runner = start_polled_runner()

      rewind(runner, :idle_since, 4 * 60)
      poll(runner)
      refute_received {:master, "/api/agents/retire", _body}

      rewind(runner, :idle_since, 60)
      %{idle_since: idle_since} = poll(runner)

      assert_received {:master, "/api/agents/retire",
                       %{agent: "agent-1", arch: "amd64", idle_since: ^idle_since, git_sha: sha}}

      assert sha == System.get_env("GIT_SHA", "unknown")
    end

    test "neither retires nor stops when not ephemeral" do
      Application.put_env(:bob, :agent_ephemeral?, false)
      refute Bob.MasterTimeout in Bob.Application.children()

      runner = start_polled_runner()

      rewind(runner, :idle_since, 60 * 60)
      poll(runner)

      assert_received {:master, "/api/queue/start", _body}
      refute_received {:master, "/api/agents/retire", _body}
    end

    test "a running or finishing Clean task leaves the agent idle, a build doesn't" do
      runner = start_polled_runner()
      rewind(runner, :idle_since, 6 * 60)
      %{idle_since: idle_since} = :sys.get_state(runner)

      clean = put_task(runner, Bob.Job.Clean)
      poll(runner)
      assert_received {:master, "/api/agents/retire", %{idle_since: ^idle_since}}

      send(runner, {clean.ref, :ok})
      poll(runner)
      assert_received {:master, "/api/agents/retire", %{idle_since: ^idle_since}}

      build = put_task(runner, QuietJob)
      poll(runner)
      refute_received {:master, "/api/agents/retire", _body}

      send(runner, {build.ref, :ok})
      assert :sys.get_state(runner).idle_since > idle_since

      Task.shutdown(clean, :brutal_kill)
      Task.shutdown(build, :brutal_kill)
    end

    test "stops claiming jobs once the master grants retirement", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/agents/retire", 200, %{retire: true})
      runner = start_polled_runner()

      rewind(runner, :idle_since, 6 * 60)
      assert %{retired?: true} = poll(runner)
      assert_received {:master, "/api/queue/start", _body}
      assert_received {:master, "/api/agents/retire", _body}

      poll(runner)

      # A finished task makes the runner look for more work.
      assert Bob.Runner.run(GatedJob, []) == :ok
      [{_ref, {GatedJob, [], nil, pid, _timer}}] = Map.to_list(:sys.get_state(runner).tasks)
      ref = Process.monitor(pid)
      send(pid, :go)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      assert :sys.get_state(runner).tasks == %{}

      refute_received {:master, _path, _body}
    end

    test "stops the VM after 30 minutes without a master response", %{master: master} do
      assert Bob.MasterTimeout in Bob.Application.children()

      Bob.FakeMaster.stub(master, "/api/queue/start", 404)
      master_timeout = start_master_timeout()
      {runner, _log} = with_log(fn -> start_polled_runner() end)

      rewind(master_timeout, :master_contact, 29 * 60)
      with_log(fn -> poll(runner) end)
      check(master_timeout)
      refute_received {:stop, _status}

      rewind(master_timeout, :master_contact, 60)
      {_state, log} = with_log(fn -> check(master_timeout) end)

      assert_received {:stop, 3}
      assert log =~ "Stopping the agent, no response from the master"
    end

    test "stops the VM after 30 minutes while a master request hangs", %{master: master} do
      master_timeout = start_master_timeout()
      runner = start_polled_runner()

      Bob.FakeMaster.stub(master, "/api/queue/start", :hang)
      send(runner, :remote_timeout)
      assert_receive {:master, "/api/queue/start", _body}

      rewind(master_timeout, :master_contact, 30 * 60)
      {_state, log} = with_log(fn -> check(master_timeout) end)

      assert_received {:stop, 3}
      assert log =~ "Stopping the agent, no response from the master"

      # The runner is still waiting on the master and can't run terminate/2.
      Process.unlink(runner)
      Process.exit(runner, :kill)
    end

    test "a master response keeps the VM running" do
      master_timeout = start_master_timeout()
      runner = start_polled_runner()

      rewind(master_timeout, :master_contact, 31 * 60)
      poll(runner)
      check(master_timeout)

      refute_received {:stop, _status}
    end
  end
end
