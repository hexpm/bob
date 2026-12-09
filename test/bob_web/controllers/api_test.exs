defmodule BobWeb.ApiTest do
  use BobWeb.ConnCase

  alias Bob.Artifacts
  alias Bob.Artifacts.Artifact

  setup do
    Bob.FakeHttpClient.reset()
    Application.put_env(:bob, :agent_secret, "secret")
    on_exit(fn -> Application.delete_env(:bob, :agent_secret) end)
    :ok
  end

  defp artifact_body() do
    JSON.encode!(%{
      kind: "otp",
      arch: "amd64",
      os: "ubuntu-24.04",
      name: "OTP-27.0",
      ref: "abc123",
      sha256: "deadbeef",
      date: "2026-01-02T03:04:05Z"
    })
  end

  test "POST /api/artifacts/add upserts an artifact and returns 204", %{conn: conn} do
    Bob.FakeHttpClient.stub(
      :put,
      "https://s3.amazonaws.com/s3.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt",
      200,
      ""
    )

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/artifacts/add", artifact_body())

    assert conn.status == 204

    assert [%Artifact{name: "OTP-27.0", ref: "abc123", built_at: ~U[2026-01-02 03:04:05.000000Z]}] =
             Repo.all(Artifact)
  end

  test "POST /api/artifacts/add rejects a missing secret with 401", %{conn: conn} do
    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/artifacts/add", artifact_body())

    assert conn.status == 401
    assert Repo.all(Artifact) == []
  end

  test "POST /api/artifacts/add rejects an invalid secret before parsing the body", %{conn: conn} do
    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "public")
      |> post(~p"/api/artifacts/add", "{")

    assert conn.status == 401
    assert Repo.all(Artifact) == []
  end

  test "POST /api/docker/add upserts a docker tag and returns 204", %{conn: conn} do
    body =
      Bob.Plug.ErlangFormat.encode_to_iodata!(%{
        repo: "hexpm/erlang-amd64",
        tag: "27.0-ubuntu-noble-20250101",
        archs: ["amd64"]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/docker/add", body)

    assert conn.status == 204

    assert Artifacts.docker_tags("hexpm/erlang-amd64") ==
             [{"27.0-ubuntu-noble-20250101", ["amd64"]}]
  end

  test "POST /api/docker/add for a per-arch erlang tag queues the elixir docker check", %{
    conn: conn
  } do
    body =
      Bob.Plug.ErlangFormat.encode_to_iodata!(%{
        repo: "hexpm/erlang-amd64",
        tag: "27.0-ubuntu-noble-20250101",
        archs: ["amd64"]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/docker/add", body)

    assert conn.status == 204

    assert Bob.Queue.queued() == [
             {Bob.Job.DockerChecker, [:elixir, "27.0", "ubuntu", "noble-20250101", "amd64"]}
           ]
  end

  test "POST /api/docker/add for an unparseable per-arch erlang tag queues nothing", %{
    conn: conn
  } do
    body =
      Bob.Plug.ErlangFormat.encode_to_iodata!(%{
        repo: "hexpm/erlang-amd64",
        tag: "latest",
        archs: ["amd64"]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/docker/add", body)

    assert conn.status == 204
    assert Bob.Queue.queued() == []
  end

  test "POST /api/docker/add for an elixir tag or a multi-arch erlang tag queues nothing", %{
    conn: conn
  } do
    for {repo, tag, archs} <- [
          {"hexpm/elixir-amd64", "1.18.0-erlang-27.0-ubuntu-noble-20250101", ["amd64"]},
          {"hexpm/erlang", "27.0-ubuntu-noble-20250101", ["amd64", "arm64"]}
        ] do
      body = Bob.Plug.ErlangFormat.encode_to_iodata!(%{repo: repo, tag: tag, archs: archs})

      conn =
        conn
        |> recycle()
        |> put_req_header("content-type", "application/vnd.bob+erlang")
        |> put_req_header("authorization", "secret")
        |> post(~p"/api/docker/add", body)

      assert conn.status == 204
    end

    assert Bob.Queue.queued() == []
  end

  test "refuses Erlang term bodies on routes that don't authenticate an agent", %{conn: conn} do
    body = Bob.Plug.ErlangFormat.encode_to_iodata!(%{"key" => "value"})

    for {method, path} <- [{"POST", "/"}, {"PUT", "/builds"}] do
      assert_raise Plug.Parsers.UnsupportedMediaTypeError, fn ->
        conn
        |> put_req_header("content-type", "application/vnd.bob+erlang")
        |> dispatch(@endpoint, method, path, body)
      end
    end
  end

  test "POST /api/docker/add rejects a missing secret with 401", %{conn: conn} do
    body =
      Bob.Plug.ErlangFormat.encode_to_iodata!(%{
        repo: "hexpm/erlang-amd64",
        tag: "27.0-ubuntu-noble-20250101",
        archs: ["amd64"]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> post(~p"/api/docker/add", body)

    assert conn.status == 401
    assert Artifacts.docker_tags("hexpm/erlang-amd64") == []
  end

  test "POST /api/queue/add with erlang body enqueues a job (atom-keyed params)", %{conn: conn} do
    body =
      Bob.Plug.ErlangFormat.encode_to_iodata!(%{
        module: Bob.Job.OTPChecker,
        args: [:tags]
      })

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/queue/add", body)

    assert conn.status == 204
    assert [{Bob.Job.OTPChecker, [:tags]}] = Bob.Queue.queued()
  end

  test "POST /api/queue/requeue puts a running job back in the queue", %{conn: conn} do
    Bob.Queue.add(Bob.Job.OTPChecker, [:tags])
    {:ok, {id, [:tags]}} = Bob.Queue.start(Bob.Job.OTPChecker)

    body = Bob.Plug.ErlangFormat.encode_to_iodata!(%{id: id})

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/queue/requeue", body)

    assert conn.status == 204
    assert [{Bob.Job.OTPChecker, [:tags]}] = Bob.Queue.queued()
  end

  defp start_jobs(conn, body) do
    conn =
      conn
      |> put_req_header("content-type", "application/vnd.bob+erlang")
      |> put_req_header("authorization", "secret")
      |> post(~p"/api/queue/start", Bob.Plug.ErlangFormat.encode_to_iodata!(body))

    assert conn.status == 200
    {:ok, %{jobs: jobs}} = Bob.Plug.ErlangFormat.decode(conn.resp_body)
    jobs
  end

  test "POST /api/queue/start stores the agent on the claimed job", %{conn: conn} do
    Bob.Queue.add(Bob.Job.OTPChecker, [:tags])

    body = %{
      jobs: [Bob.Job.OTPChecker],
      max_weight: 20,
      weights: %{},
      agent: "bob-agent-amd64-abc"
    }

    assert [{id, Bob.Job.OTPChecker, [:tags]}] = start_jobs(conn, body)
    assert Repo.get!(Bob.Queue.Job, id).agent == "bob-agent-amd64-abc"
  end

  test "POST /api/queue/start without an agent claims the job without one", %{conn: conn} do
    Bob.Queue.add(Bob.Job.OTPChecker, [:tags])
    body = %{jobs: [Bob.Job.OTPChecker], max_weight: 20, weights: %{}}

    assert [{id, Bob.Job.OTPChecker, [:tags]}] = start_jobs(conn, body)
    assert %{state: "running", agent: nil} = Repo.get!(Bob.Queue.Job, id)
  end

  test "POST /api/queue/start gives an agent granted retirement no jobs", %{conn: conn} do
    Repo.insert!(%Bob.Autoscaler.Agent{
      name: "bob-agent-amd64-retired",
      arch: "amd64",
      zone: "us-central1-a",
      machine_type: "c3d-highcpu-8",
      provisioning_model: "SPOT",
      status: "RUNNING",
      deleted_at: DateTime.utc_now()
    })

    Bob.Queue.add(Bob.Job.OTPChecker, [:tags])

    body = %{
      jobs: [Bob.Job.OTPChecker],
      max_weight: 20,
      weights: %{},
      agent: "bob-agent-amd64-retired"
    }

    assert start_jobs(conn, body) == []
    assert [{Bob.Job.OTPChecker, [:tags]}] = Bob.Queue.queued()
  end

  test "GET /status still returns 200 at the root", %{conn: conn} do
    conn = get(conn, "/status")
    assert conn.status == 200
  end
end
