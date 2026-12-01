defmodule BobWeb.ArtifactController do
  use BobWeb, :controller

  def add(conn, params) do
    Bob.Artifacts.add(%{
      kind: params["kind"],
      arch: params["arch"],
      os: params["os"],
      name: params["name"],
      ref: params["ref"],
      sha256: params["sha256"],
      built_at: params["date"]
    })

    send_resp(conn, 204, "")
  end

  def add_docker(conn, params) do
    Bob.Artifacts.add_docker_tag(params.repo, params.tag, params.archs)
    queue_elixir_builds(params.repo, params.tag)
    send_resp(conn, 204, "")
  end

  # Elixir images are built FROM the same arch's Erlang image, so a new
  # per-arch Erlang tag can make Elixir builds possible.
  defp queue_elixir_builds("hexpm/erlang-" <> arch, tag) do
    case Bob.Job.DockerChecker.parse_erlang_tag(tag) do
      {:ok, {erlang, os, os_version}} ->
        Bob.Queue.add(Bob.Job.DockerChecker, [:elixir, erlang, os, os_version, arch])

      :error ->
        :ok
    end
  end

  defp queue_elixir_builds(_repo, _tag), do: :ok
end
