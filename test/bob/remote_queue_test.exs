defmodule Bob.RemoteQueueTest do
  use Bob.DataCase

  import ExUnit.CaptureLog

  alias Bob.RemoteQueue

  defmodule SharedTestJob do
    def priority(), do: 2
    def weight(), do: 4
    def concurrency(), do: :shared
  end

  defmodule UnsharedTestJob do
    def priority(), do: 2
    def weight(), do: 4
    def concurrency(), do: __MODULE__
  end

  describe "start_jobs/3" do
    test "start single job" do
      Bob.Queue.add(SharedTestJob, [:arg1])

      assert [{_id, SharedTestJob, [:arg1]}] = RemoteQueue.start_jobs([SharedTestJob], 100, %{})
    end

    test "start multiple jobs" do
      Bob.Queue.add(SharedTestJob, [:arg1])
      Bob.Queue.add(SharedTestJob, [:arg2])
      Bob.Queue.add(SharedTestJob, [:arg3])

      assert [
               {_id1, SharedTestJob, [:arg1]},
               {_id2, SharedTestJob, [:arg2]},
               {_id3, SharedTestJob, [:arg3]}
             ] = RemoteQueue.start_jobs([SharedTestJob], 100, %{})
    end

    test "dont start unless queued" do
      assert [] = RemoteQueue.start_jobs([SharedTestJob], 100, %{})
    end

    test "dont start when weight is too high" do
      Bob.Queue.add(SharedTestJob, [:arg1])
      assert [] = RemoteQueue.start_jobs([SharedTestJob], 3, %{})
    end

    test "only start one before weight is too high" do
      Bob.Queue.add(SharedTestJob, [:arg1])
      Bob.Queue.add(SharedTestJob, [:arg2])
      Bob.Queue.add(SharedTestJob, [:arg3])

      assert [{_id1, SharedTestJob, [:arg1]}] = RemoteQueue.start_jobs([SharedTestJob], 5, %{})
      assert [{_id1, SharedTestJob, [:arg2]}] = RemoteQueue.start_jobs([SharedTestJob], 4, %{})
    end

    test "jobs with different keys do not share weights" do
      Bob.Queue.add(SharedTestJob, [:arg1])
      Bob.Queue.add(SharedTestJob, [:arg2])
      Bob.Queue.add(UnsharedTestJob, [:arg1])
      Bob.Queue.add(UnsharedTestJob, [:arg2])

      assert [{_id1, SharedTestJob, [:arg1]}, {_id2, UnsharedTestJob, [:arg1]}] =
               RemoteQueue.start_jobs([SharedTestJob, UnsharedTestJob], 5, %{})
    end

    test "starts every queued master checker job (each implements the job contract)" do
      for module <- [
            Bob.Job.OTPChecker,
            Bob.Job.DockerChecker,
            Bob.Job.Reconcile,
            Bob.Job.ReconcileBaseImages
          ] do
        Bob.Queue.add(module, [])
        assert [{_id, ^module, []}] = RemoteQueue.start_jobs([module], 100, %{})
      end
    end
  end

  describe "requests to the master" do
    setup do
      env = %{remote_jobs: [SharedTestJob], agent_name: "agent-1", agent_arch: "arm64"}
      previous = Map.new(env, fn {key, _value} -> {key, Application.get_env(:bob, key)} end)
      Enum.each(env, fn {key, value} -> Application.put_env(:bob, key, value) end)

      on_exit(fn ->
        Enum.each(previous, fn {key, value} -> Application.put_env(:bob, key, value) end)
      end)

      %{master: Bob.FakeMaster.start()}
    end

    test "remote_queue/2 sends the agent name with the claim", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/queue/start", 200, %{jobs: [{7, SharedTestJob, [:arg]}]})

      assert RemoteQueue.remote_queue(10, %{shared: 4}) ==
               {:ok, [{{:remote, 7}, SharedTestJob, [:arg]}]}

      assert_received {:master, "/api/queue/start",
                       %{
                         jobs: [SharedTestJob],
                         max_weight: 10,
                         weights: %{shared: 4},
                         agent: "agent-1"
                       }}
    end

    test "remote_queue/2 returns :error when the master fails", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/queue/start", 404)

      {result, log} = with_log(fn -> RemoteQueue.remote_queue(10, %{}) end)

      assert result == :error
      assert log =~ "Bob master request failed"
    end

    test "retire/1 sends the agent, arch, idle time and commit", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/agents/retire", 200, %{retire: true})

      assert RemoteQueue.retire(1_700_000_000) == {:ok, true}

      assert_received {:master, "/api/agents/retire",
                       %{
                         agent: "agent-1",
                         arch: "arm64",
                         idle_since: 1_700_000_000,
                         git_sha: git_sha
                       }}

      assert git_sha == System.get_env("GIT_SHA", "unknown")

      Bob.FakeMaster.stub(master, "/api/agents/retire", 200, %{retire: false})
      assert RemoteQueue.retire(1_700_000_000) == {:ok, false}
    end

    test "retire/1 returns :error when the master fails", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/agents/retire", 404)

      assert {:error, _log} = with_log(fn -> RemoteQueue.retire(1_700_000_000) end)
    end

    test "a job report the master fails doesn't raise", %{master: master} do
      Bob.FakeMaster.stub(master, "/api/queue/success", 404)

      assert {:ok, log} = with_log(fn -> RemoteQueue.success({:remote, 7}) end)
      assert log =~ "Bob master request failed"
      assert_received {:master, "/api/queue/success", %{id: 7}}
    end
  end
end
