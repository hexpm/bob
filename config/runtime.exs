import Config

if config_env() == :prod do
  jobs_fun = fn env ->
    {result, _bindings} = Code.eval_string(System.fetch_env!(env))
    result
  end

  # Anything but "live" means dry run.
  cleanup_mode = fn ->
    case System.get_env("BOB_DOCKER_CLEANUP_MODE", "dry_run") do
      "live" -> :live
      _other -> :dry_run
    end
  end

  master? = System.fetch_env!("BOB_WHO") == "master"

  config :bob,
    dockerhub_username: System.get_env("BOB_DOCKERHUB_USERNAME"),
    dockerhub_password: System.get_env("BOB_DOCKERHUB_PASSWORD"),
    agent_secret: System.fetch_env!("BOB_AGENT_SECRET"),
    master?: master?,
    parallel_jobs: String.to_integer(System.fetch_env!("BOB_PARALLEL_JOBS")),
    agent_name: System.fetch_env!("BOB_HOSTNAME")

  # The master runs the checkers, the queue, the S3 store, the autoscaler and
  # the web UI with its login, and signs its S3 requests with session
  # credentials for AWS_ROLE_ARN. Agents run the build jobs they claim from the
  # master, which upload with the aws CLI and its AWS_* variables.
  if master? do
    config :bob,
      local_jobs: jobs_fun.("BOB_LOCAL_JOBS"),
      hexpm_url: System.get_env("BOB_HEXPM_URL", "https://hex.pm"),
      docker_cleanup_mode: cleanup_mode.(),
      builds_sign_key: System.get_env("BOB_BUILDS_SIGN_KEY"),
      github_user: System.fetch_env!("BOB_GITHUB_USER"),
      github_token: System.fetch_env!("BOB_GITHUB_TOKEN"),
      oauth_client_id: System.fetch_env!("BOB_OAUTH_CLIENT_ID"),
      oauth_client_secret: System.fetch_env!("BOB_OAUTH_CLIENT_SECRET")

    config :bob,
      aws_web_identity: %{
        role: System.fetch_env!("AWS_ROLE_ARN"),
        token_path: System.fetch_env!("AWS_WEB_IDENTITY_TOKEN_FILE")
      }

    config :bob,
      autoscaler_max_agents: %{
        "amd64" => String.to_integer(System.get_env("BOB_AUTOSCALER_MAX_AGENTS_AMD64", "0")),
        "arm64" => String.to_integer(System.get_env("BOB_AUTOSCALER_MAX_AGENTS_ARM64", "0"))
      },
      autoscaler_vcpu_hour_budget:
        String.to_integer(System.get_env("BOB_AUTOSCALER_VCPU_HOUR_BUDGET", "800"))

    bob_host = System.fetch_env!("BOB_HOST")

    config :bob, BobWeb.Endpoint,
      server: true,
      url: [host: bob_host, port: 443, scheme: "https"],
      http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("BOB_PORT") || "4003")],
      secret_key_base: System.fetch_env!("SECRET_KEY_BASE"),
      check_origin: ["https://#{bob_host}"]
  else
    agent_ephemeral? = System.get_env("BOB_AGENT_EPHEMERAL") == "true"

    config :bob,
      master_url: System.fetch_env!("BOB_MASTER_URL"),
      remote_jobs: jobs_fun.("BOB_REMOTE_JOBS"),
      agent_ephemeral?: agent_ephemeral?,
      job_output_bucket: System.get_env("BOB_JOB_OUTPUT_BUCKET")

    # Ephemeral agents are autoscaled VMs that retire when idle and stop their
    # VM when the master is unreachable.
    if agent_ephemeral? do
      config :bob, agent_arch: System.fetch_env!("BOB_AGENT_ARCH")
    end
  end

  # GIT_SHA is baked into the image and matches the release CI creates in
  # Sentry, so issues resolved via commits auto-resolve when the deploy
  # carrying the fix is registered.
  sentry_release =
    case System.get_env("GIT_SHA") do
      sha when sha in [nil, "", "unknown"] -> nil
      sha -> sha
    end

  # The autoscaler runs agents on the master's own commit.
  config :bob, git_sha: sentry_release

  config :sentry,
    dsn: System.fetch_env!("BOB_SENTRY_DSN"),
    environment_name: System.fetch_env!("BOB_ENV"),
    release: sentry_release,
    tags: %{
      bob_who: System.fetch_env!("BOB_WHO"),
      bob_hostname: System.fetch_env!("BOB_HOSTNAME")
    }

  if metrics_port = System.get_env("BOB_METRICS_PORT") do
    config :bob, metrics_port: String.to_integer(metrics_port)
  end
end
