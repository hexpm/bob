defmodule BobWeb.EndpointConfigTest do
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)
  @prod_runtime_env %{
    "AWS_ROLE_ARN" => "arn:aws:iam::123456789012:role/bob-prod",
    "AWS_WEB_IDENTITY_TOKEN_FILE" => "/var/run/secrets/aws/token",
    "BOB_AGENT_SECRET" => "secret",
    "BOB_ENV" => "prod",
    "BOB_GITHUB_TOKEN" => "github-token",
    "BOB_GITHUB_USER" => "hexbob",
    "BOB_HOST" => "bob.hex.pm",
    "BOB_HOSTNAME" => "gce",
    "BOB_LOCAL_JOBS" => "[]",
    "BOB_OAUTH_CLIENT_ID" => "client-id",
    "BOB_OAUTH_CLIENT_SECRET" => "client-secret",
    "BOB_PARALLEL_JOBS" => "10",
    "BOB_PORT" => "4003",
    "BOB_SENTRY_DSN" => "https://public@example.com/1",
    "BOB_WHO" => "master",
    "SECRET_KEY_BASE" => String.duplicate("a", 64)
  }
  @agent_runtime_env %{
    "BOB_AGENT_ARCH" => "arm64",
    "BOB_AGENT_EPHEMERAL" => "true",
    "BOB_AGENT_SECRET" => "secret",
    "BOB_DOCKERHUB_PASSWORD" => "dockerhub-token",
    "BOB_DOCKERHUB_USERNAME" => "hexbob",
    "BOB_ENV" => "prod",
    "BOB_HOSTNAME" => "bob-agent-arm64-abcdefgh",
    "BOB_JOB_OUTPUT_BUCKET" => "hexpm-bob-job-output",
    "BOB_MASTER_URL" => "https://bob.hex.pm",
    "BOB_PARALLEL_JOBS" => "8",
    "BOB_REMOTE_JOBS" => ~s([{Bob.Job.BuildOTP, "arm64"}, Bob.Job.DockerManifest]),
    "BOB_SENTRY_DSN" => "https://public@example.com/1",
    "BOB_WHO" => "agent"
  }

  test "configured cookie session secret keys satisfy Plug's minimum length" do
    for env <- [:dev, :test] do
      endpoint_config =
        @config_dir
        |> Path.join("#{env}.exs")
        |> Config.Reader.read!(env: env)
        |> get_in([:bob, BobWeb.Endpoint])

      secret_key_base = Keyword.fetch!(endpoint_config, :secret_key_base)

      assert byte_size(secret_key_base) >= 64
    end
  end

  test "favicon assets are served as static paths" do
    assert "favicon.ico" in BobWeb.static_paths()
    assert "images" in BobWeb.static_paths()
  end

  test "prod runtime endpoint config uses a schemed LiveView origin" do
    with_env(@prod_runtime_env, fn ->
      endpoint_config =
        @config_dir
        |> Path.join("runtime.exs")
        |> Config.Reader.read!(env: :prod)
        |> get_in([:bob, BobWeb.Endpoint])

      assert Keyword.fetch!(endpoint_config, :url)[:host] == "bob.hex.pm"
      assert Keyword.fetch!(endpoint_config, :check_origin) == ["https://bob.hex.pm"]
    end)
  end

  test "prod runtime config gives the master its AWS web identity role" do
    with_env(@prod_runtime_env, fn ->
      config = @config_dir |> Path.join("runtime.exs") |> Config.Reader.read!(env: :prod)

      assert config[:bob][:aws_web_identity] == %{
               role: "arn:aws:iam::123456789012:role/bob-prod",
               token_path: "/var/run/secrets/aws/token"
             }

      refute config[:ex_aws]
    end)
  end

  test "prod runtime config reads only the master's environment on the master" do
    with_env(@prod_runtime_env, fn ->
      config = @config_dir |> Path.join("runtime.exs") |> Config.Reader.read!(env: :prod)

      assert config[:bob][:master?]
      assert config[:bob][:local_jobs] == []
      assert config[:bob][:github_token] == "github-token"

      for key <- [:master_url, :remote_jobs, :agent_ephemeral?, :agent_arch, :job_output_bucket] do
        refute Keyword.has_key?(config[:bob], key)
      end
    end)
  end

  test "prod runtime config reads only the agent's environment on an agent" do
    with_env(@agent_runtime_env, fn ->
      config = @config_dir |> Path.join("runtime.exs") |> Config.Reader.read!(env: :prod)

      refute config[:bob][:master?]
      assert config[:bob][:master_url] == "https://bob.hex.pm"
      assert config[:bob][:remote_jobs] == [{Bob.Job.BuildOTP, "arm64"}, Bob.Job.DockerManifest]
      assert config[:bob][:agent_ephemeral?]
      assert config[:bob][:agent_arch] == "arm64"
      assert config[:bob][:job_output_bucket] == "hexpm-bob-job-output"
      assert config[:bob][:dockerhub_username] == "hexbob"
      assert config[:bob][:dockerhub_password] == "dockerhub-token"

      for key <- [
            :local_jobs,
            :hexpm_url,
            :docker_cleanup_mode,
            :github_user,
            :github_token,
            :oauth_client_id,
            :oauth_client_secret,
            :aws_web_identity,
            :autoscaler_max_agents,
            :autoscaler_vcpu_hour_budget,
            BobWeb.Endpoint
          ] do
        refute Keyword.has_key?(config[:bob], key)
      end
    end)
  end

  defp with_env(env, fun) do
    previous = Map.new(Map.keys(env), &{&1, System.get_env(&1)})

    try do
      System.put_env(env)
      fun.()
    after
      for {key, value} <- previous do
        if value do
          System.put_env(key, value)
        else
          System.delete_env(key)
        end
      end
    end
  end
end
