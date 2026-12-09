defmodule Bob.DockerScriptTest do
  use ExUnit.Case

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    bin = Path.join(directory, "bin")
    state = Path.join(directory, "state")
    File.mkdir_p!(bin)
    File.mkdir_p!(state)

    write_command(bin, "docker", ~S"""
    printf '%s\n' "$*" >> "$BOB_TEST_STATE/docker"

    case "$*" in
      "buildx imagetools inspect --raw "*) echo '{}' ;;
      "buildx imagetools inspect "*)
        case "$BOB_TEST_INSPECT" in
          found) echo "Name: $4" ;;
          not_found) echo "ERROR: $4: not found" >&2; exit 1 ;;
          error) echo "ERROR: failed to do request: Head \"https://registry-1.docker.io/v2/\": 503 Service Unavailable" >&2; exit 1 ;;
        esac
        ;;
      "build "* | "run "* | "push "*) ;;
      *) echo "Unexpected docker command: $*" >&2; exit 1 ;;
    esac
    """)

    write_command(bin, "cosign", ~S"""
    printf '%s\n' "$*" >> "$BOB_TEST_STATE/cosign"
    """)

    env = [
      {"PATH", bin <> ":" <> System.fetch_env!("PATH")},
      {"SCRIPT_DIR", Application.app_dir(:bob, "priv/scripts")},
      {"BOB_COSIGN_KEY", "gcpkms://test"},
      {"BOB_TEST_STATE", state}
    ]

    %{directory: directory, state: state, env: env}
  end

  scripts = [
    {"erlang.sh", ["28.0.2", "alpine", "3.22.1", "amd64"], "hexpm/erlang-amd64",
     "28.0.2-alpine-3.22.1"},
    {"elixir.sh", ["1.18.4", "28.0.2", "alpine", "3.22.1", "amd64"], "hexpm/elixir-amd64",
     "1.18.4-erlang-28.0.2-alpine-3.22.1"}
  ]

  for {script, args, repo, tag} <- scripts do
    describe script do
      test "skips build and push when the tag exists", context do
        assert {_output, 0} = run(context, unquote(script), unquote(args), "found")

        assert [
                 unquote("buildx imagetools inspect docker.io/#{repo}:#{tag}"),
                 unquote("buildx imagetools inspect --raw #{repo}:#{tag}")
               ] = commands(context, "docker")

        assert commands(context, "cosign") == [sign_command(unquote(repo))]
      end

      test "builds and pushes when the tag is not found", context do
        assert {_output, 0} = run(context, unquote(script), unquote(args), "not_found")

        assert [
                 unquote("buildx imagetools inspect docker.io/#{repo}:#{tag}"),
                 unquote("build ") <> _,
                 unquote("run --rm #{repo}:#{tag} ") <> _,
                 unquote("push docker.io/#{repo}:#{tag}"),
                 unquote("buildx imagetools inspect --raw #{repo}:#{tag}")
               ] = commands(context, "docker")

        assert commands(context, "cosign") == [sign_command(unquote(repo))]
      end

      test "fails without building or pushing when inspect fails with another error",
           context do
        assert {output, 1} = run(context, unquote(script), unquote(args), "error")
        assert output =~ "503 Service Unavailable"

        assert commands(context, "docker") == [
                 unquote("buildx imagetools inspect docker.io/#{repo}:#{tag}")
               ]

        refute File.exists?(Path.join(context.state, "cosign"))
      end
    end
  end

  defp sign_command(repo) do
    digest = :crypto.hash(:sha256, "{}\n") |> Base.encode16(case: :lower)
    "sign --yes --key gcpkms://test #{repo}@sha256:#{digest}"
  end

  defp commands(context, name) do
    context.state |> Path.join(name) |> File.read!() |> String.split("\n", trim: true)
  end

  defp run(context, script, args, inspect) do
    System.cmd("bash", [Application.app_dir(:bob, "priv/scripts/docker/#{script}") | args],
      cd: context.directory,
      env: [{"BOB_TEST_INSPECT", inspect} | context.env],
      stderr_to_stdout: true
    )
  end

  defp write_command(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/bin/bash\nset -euo pipefail\n" <> body)
    File.chmod!(path, 0o755)
  end
end
