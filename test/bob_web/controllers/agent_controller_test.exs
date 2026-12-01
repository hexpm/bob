defmodule BobWeb.AgentControllerTest do
  # These tests change the application environment and the fake GCE handler.
  use BobWeb.ConnCase, async: false

  alias Bob.Autoscaler.Agent
  alias Bob.FakeGCE

  setup do
    git_sha = Application.get_env(:bob, :git_sha)
    Application.put_env(:bob, :agent_secret, "secret")
    Application.put_env(:bob, :git_sha, "abc1234")

    on_exit(fn ->
      FakeGCE.reset()
      Application.delete_env(:bob, :agent_secret)
      Application.put_env(:bob, :git_sha, git_sha)
    end)

    test = self()

    FakeGCE.stub(fn {:delete_instance, _zone, _name} = request ->
      send(test, {:gce, request})
      :ok
    end)

    ref = :telemetry_test.attach_event_handlers(self(), [[:bob, :autoscaler, :delete]])
    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, telemetry: ref}
  end

  defp insert_agent(name, attrs \\ []) do
    defaults = %{
      name: name,
      arch: "amd64",
      zone: "us-central1-c",
      machine_type: "c3d-highcpu-8",
      provisioning_model: "SPOT",
      status: "RUNNING"
    }

    Repo.insert!(struct(Agent, Map.merge(defaults, Map.new(attrs))))
  end

  defp retire(conn, agent, opts \\ []) do
    idle_minutes = Keyword.get(opts, :idle_minutes, 5)

    body = %{
      agent: agent,
      arch: Keyword.get(opts, :arch, "amd64"),
      idle_since: System.os_time(:second) - idle_minutes * 60,
      git_sha: Keyword.get(opts, :git_sha, "abc1234")
    }

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", Keyword.get(opts, :secret, "secret"))
      |> post(~p"/api/agents/retire", Bob.Plug.ErlangFormat.encode_to_iodata!(body))

    if conn.status == 200 do
      {:ok, %{retire: retire?}} = Bob.Plug.ErlangFormat.decode(conn.resp_body)
      retire?
    else
      conn.status
    end
  end

  test "grants an agent of an arch with another alive agent and deletes it", %{
    conn: conn,
    telemetry: ref
  } do
    insert_agent("bob-agent-amd64-one")
    insert_agent("bob-agent-amd64-two", status: "PROVISIONING")

    assert retire(conn, "bob-agent-amd64-one") == true

    assert_received {:gce, {:delete_instance, "us-central1-c", "bob-agent-amd64-one"}}
    assert %{deleted_at: %DateTime{}} = Repo.get_by!(Agent, name: "bob-agent-amd64-one")

    assert_received {[:bob, :autoscaler, :delete], ^ref, %{count: 1},
                     %{arch: "amd64", reason: "retired"}}

    # The retired agent no longer counts as alive for the other one.
    assert retire(conn, "bob-agent-amd64-two") == false
  end

  test "denies the last agent of an arch until it has been idle 30 minutes", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    insert_agent("bob-agent-arm64-one", arch: "arm64")
    insert_agent("bob-agent-amd64-gone", gone_at: DateTime.utc_now())

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 29) == false
    refute_received {:gce, _request}

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 30) == true
    assert_received {:gce, {:delete_instance, _zone, "bob-agent-amd64-one"}}
  end

  test "grants an agent on another commit than the master", %{conn: conn, telemetry: ref} do
    insert_agent("bob-agent-amd64-one")

    assert retire(conn, "bob-agent-amd64-one", git_sha: "0ld5ha0") == true

    assert_received {[:bob, :autoscaler, :delete], ^ref, %{count: 1},
                     %{arch: "amd64", reason: "version"}}
  end

  test "denies every agent while build jobs of its arch are queued", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    insert_agent("bob-agent-amd64-two")
    Bob.Queue.add({Bob.Job.BuildOTP, "amd64"}, ["OTP-29.1.3", "abc", "ubuntu-24.04"])

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 60, git_sha: "0ld5ha0") == false
    refute_received {:gce, _request}
  end

  test "denies an agent with a job running on it", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    insert_agent("bob-agent-amd64-two")
    Bob.Queue.add({Bob.Job.BuildOTP, "amd64"}, ["OTP-29.1.3", "abc", "ubuntu-24.04"])
    {:ok, _job} = Bob.Queue.start({Bob.Job.BuildOTP, "amd64"}, "bob-agent-amd64-one")

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 60, git_sha: "0ld5ha0") == false
    refute_received {:gce, _request}

    assert retire(conn, "bob-agent-amd64-two", idle_minutes: 60) == true
  end

  test "work queued for another arch doesn't hold an agent back", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    Bob.Queue.add({Bob.Job.BuildOTP, "arm64"}, ["OTP-29.1.3", "abc", "ubuntu-24.04"])

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 30) == true
  end

  test "answers a repeated request after a grant without deleting again", %{conn: conn} do
    insert_agent("bob-agent-amd64-one", deleted_at: DateTime.utc_now())

    assert retire(conn, "bob-agent-amd64-one") == true
    refute_received {:gce, _request}
  end

  test "denies an agent that isn't a known instance of the arch", %{conn: conn} do
    insert_agent("bob-agent-arm64-one", arch: "arm64")

    assert retire(conn, "bob-amd64", idle_minutes: 60) == false
    assert retire(conn, "bob-agent-arm64-one", idle_minutes: 60) == false
    refute_received {:gce, _request}
  end

  test "deletes the instance after recording the grant", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    test = self()

    FakeGCE.stub(fn {:delete_instance, _zone, name} ->
      send(
        test,
        {:deleted, name, Repo.in_transaction?(), Repo.get_by!(Agent, name: name).deleted_at}
      )

      :ok
    end)

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 30) == true
    assert_received {:deleted, "bob-agent-amd64-one", false, %DateTime{}}
  end

  test "keeps the grant when the delete fails", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")
    FakeGCE.stub(fn {:delete_instance, _zone, _name} -> {:error, {:http, 500, ""}} end)

    {result, _log} =
      ExUnit.CaptureLog.with_log(fn -> retire(conn, "bob-agent-amd64-one", idle_minutes: 30) end)

    assert result == true
    assert %{deleted_at: %DateTime{}} = Repo.get_by!(Agent, name: "bob-agent-amd64-one")
  end

  test "rejects a request without the agent secret", %{conn: conn} do
    insert_agent("bob-agent-amd64-one")

    assert retire(conn, "bob-agent-amd64-one", idle_minutes: 60, secret: "wrong") == 401
    refute_received {:gce, _request}
  end
end
