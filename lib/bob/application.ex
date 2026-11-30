defmodule Bob.Application do
  use Application

  def start(_type, _args) do
    :logger.add_handler(:sentry_handler, Sentry.LoggerHandler, %{})
    BobWeb.BanditTelemetry.attach()

    setup_docker()
    setup_gcp_credentials()
    auth_docker()
    validate_jobs()

    File.mkdir_p!(Bob.tmp_dir())

    opts = [strategy: :one_for_one, name: Bob.Supervisor]
    Supervisor.start_link(children(), opts)
  end

  @doc false
  # PromEx has to start before the repo. Its Ecto plugin picks up the pool size,
  # timeout and repo name from the telemetry event the repo emits once, when it
  # starts, and the Ecto dashboard reads its repo dropdown from those.
  def children() do
    children =
      [Bob.PromEx, initialize_counters(Bob.PromEx.Plugins.Bob)] ++
        repo_children() ++
        [
          {Finch, name: Bob.Finch},
          {Task.Supervisor, [name: Bob.Tasks]},
          {Phoenix.PubSub, name: Bob.PubSub},
          autoscaler_spec(),
          Bob.Cache,
          Bob.DockerHub.RateLimiter,
          Bob.DockerHub.Auth,
          master_timeout_spec(),
          runner_spec(),
          {Bob.Schedule, [schedule()]},
          BobWeb.Endpoint,
          metrics_server_spec()
        ]

    Enum.reject(children, &is_nil/1)
  end

  defp repo_children() do
    if Application.get_env(:bob, :master?) do
      [
        initialize_counters(Bob.PromEx.Plugins.DbConnection),
        initialize_counters(Bob.PromEx.Plugins.Autoscaler),
        {DBConnection.TelemetryListener, name: Bob.Repo.TelemetryListener},
        Bob.Repo
      ] ++ maintenance_children()
    else
      []
    end
  end

  defp initialize_counters(plugin) do
    %{id: {plugin, :initialize_counters}, start: {plugin, :initialize_counters, []}}
  end

  # Serves Prometheus metrics on a port separate from the main endpoint
  defp metrics_server_spec() do
    if port = Application.get_env(:bob, :metrics_port) do
      {Bandit, plug: {PromEx.Plug, prom_ex_module: Bob.PromEx}, port: port}
    end
  end

  if Mix.env() == :test do
    defp maintenance_children(), do: []
  else
    defp maintenance_children(), do: [Bob.Queue.Maintenance]
  end

  defp setup_docker() do
    if config = System.get_env("BOB_DOCKER_CONFIG") do
      config = fix_env_newlines(config)
      File.mkdir_p!(Path.expand("~/.docker"))
      File.write!(Path.expand("~/.docker/config.json"), config)
    end
  end

  defp setup_gcp_credentials() do
    if credentials = System.get_env("BOB_GCP_CREDENTIALS") do
      credentials = fix_env_newlines(credentials)
      File.mkdir_p!("/gcp")
      File.write!("/gcp/keyfile.json", credentials)
    end
  end

  defp auth_docker() do
    username = Application.get_env(:bob, :dockerhub_username)
    password = Application.get_env(:bob, :dockerhub_password)

    if username && password do
      {_, 0} =
        System.cmd("docker", ~w(login docker.io --username #{username} --password #{password}),
          stderr_to_stdout: true,
          parallelism: true
        )
    end
  end

  defp fix_env_newlines(string) do
    if System.get_env("BOB_FIX_ENV_NEWLINES") do
      # This is an artifact from using docker .env files which don't support \n
      string
      |> String.replace(~r"(?<!\\)\\n", "\n")
      |> String.replace("\\\\n", "\\n")
    else
      string
    end
  end

  defp validate_jobs() do
    validate_jobs(Application.get_env(:bob, :local_jobs))
    validate_jobs(Application.get_env(:bob, :remote_jobs))
  end

  defp validate_jobs(jobs) do
    true =
      Enum.all?(jobs, fn
        {module, _key} -> Code.ensure_loaded?(module)
        module -> Code.ensure_loaded?(module)
      end)
  end

  defp master_timeout_spec() do
    if not Application.get_env(:bob, :master?) and Application.get_env(:bob, :agent_ephemeral?) do
      Bob.MasterTimeout
    end
  end

  if Mix.env() == :test do
    defp autoscaler_spec(), do: nil
  else
    defp autoscaler_spec() do
      if Application.get_env(:bob, :master?), do: Bob.Autoscaler
    end
  end

  if Mix.env() == :test do
    defp runner_spec(), do: Supervisor.child_spec({Task, fn -> :ok end}, id: :runner)
  else
    defp runner_spec(), do: Bob.Runner
  end

  defp schedule() do
    if Application.get_env(:bob, :master?) do
      Application.get_env(:bob, :master_schedule)
    else
      Application.get_env(:bob, :agent_schedule)
    end
  end
end
