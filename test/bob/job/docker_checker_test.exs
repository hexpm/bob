defmodule Bob.Job.DockerCheckerTest do
  use Bob.DataCase

  import ExUnit.CaptureLog

  alias Bob.Job.DockerChecker
  alias Bob.Artifacts
  alias Bob.Artifacts.BaseImageTag
  alias Bob.Queue.Job

  setup do
    Bob.FakeGitHub.reset()
    Bob.Cache.clear()
    :ok
  end

  describe "latest_erlang_refs/1" do
    test "keeps only the newest ref per major.minor line" do
      refs = ["OTP-26.2", "OTP-26.2.5", "OTP-26.2.5.21", "OTP-26.1.2", "OTP-27.0"]

      assert DockerChecker.latest_erlang_refs(refs) ==
               ["OTP-27.0", "OTP-26.2.5.21", "OTP-26.1.2"]
    end

    test "orders multi-component patch versions numerically" do
      refs = ["OTP-26.2.5.3", "OTP-26.2.5.21"]

      assert DockerChecker.latest_erlang_refs(refs) == ["OTP-26.2.5.21"]
    end

    test "drops prereleases once a stable release exists in the line" do
      refs = ["OTP-29.0-rc1", "OTP-29.0-rc3", "OTP-29.0.2"]

      assert DockerChecker.latest_erlang_refs(refs) == ["OTP-29.0.2"]
    end

    test "keeps the newest prerelease in a line without stable releases" do
      refs = ["OTP-30.0-rc1", "OTP-30.0-rc2", "OTP-29.0.2"]

      assert DockerChecker.latest_erlang_refs(refs) == ["OTP-30.0-rc2", "OTP-29.0.2"]
    end

    test "is independent of input order" do
      refs = ["OTP-26.2.5.21", "OTP-27.0", "OTP-26.2", "OTP-26.1.2", "OTP-26.2.5"]

      assert DockerChecker.latest_erlang_refs(refs) ==
               ["OTP-27.0", "OTP-26.2.5.21", "OTP-26.1.2"]
    end
  end

  describe "erlang_released_at/1 and elixir_released_at/1" do
    test "look up the GitHub release dates" do
      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-29.1.3", "2026-11-24T10:00:00Z"),
        otp_release("not-a-version", "2026-11-24T10:00:00Z")
      ])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.20.5", ["29"], "2026-11-23T09:00:00Z")
      ])

      assert DockerChecker.erlang_released_at("29.1.3") == ~U[2026-11-24 10:00:00Z]
      assert DockerChecker.erlang_released_at("28.0") == nil
      assert DockerChecker.elixir_released_at("1.20.5") == ~U[2026-11-23 09:00:00Z]
      assert DockerChecker.elixir_released_at("1.19.5") == nil
    end
  end

  describe "latest_elixir_builds/1" do
    test "keeps only the newest build per elixir minor and otp major" do
      builds = [
        {"v1.19.0", "27"},
        {"v1.19.5", "27"},
        {"v1.19.5", "28"},
        {"v1.18.4", "27"}
      ]

      assert DockerChecker.latest_elixir_builds(builds) ==
               [{"v1.19.5", "28"}, {"v1.19.5", "27"}, {"v1.18.4", "27"}]
    end

    test "drops prereleases once a stable release exists in the minor" do
      builds = [{"v1.19.0-rc.0", "27"}, {"v1.19.5", "27"}]

      assert DockerChecker.latest_elixir_builds(builds) == [{"v1.19.5", "27"}]
    end

    test "normalizes two-component versions" do
      builds = [{"v1.18", "27"}, {"v1.18.4", "27"}]

      assert DockerChecker.latest_elixir_builds(builds) == [{"v1.18.4", "27"}]
    end
  end

  describe "elixir_builds/0" do
    test "uses OTP-specific zip assets from GitHub releases" do
      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27", "26", "exe-25"]),
        release("v1.18.4", ["27", "26"]),
        release("v1.20-latest", ["29"]),
        release("v1.9.4", ["21"]),
        release("v1.11.0-rc.0", ["23"])
      ])

      assert DockerChecker.elixir_builds() ==
               [
                 {"v1.18.4", "27"},
                 {"v1.18.4", "26"},
                 {"v1.18.0", "27"},
                 {"v1.18.0", "26"}
               ]
    end
  end

  describe "expected_erlang_tags/0" do
    test "crosses only the latest patch per minor with current base images" do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})

      Bob.FakeGitHub.stub_refs("erlang/otp", [
        {"OTP-26.2.5", "sha1"},
        {"OTP-26.2.5.21", "sha2"},
        {"OTP-27.0", "sha3"}
      ])

      assert Enum.sort(DockerChecker.expected_erlang_tags()) ==
               Enum.sort([
                 {"26.2.5.21", "ubuntu", "noble-20250101", "amd64"},
                 {"26.2.5.21", "ubuntu", "noble-20250101", "arm64"},
                 {"27.0", "ubuntu", "noble-20250101", "amd64"},
                 {"27.0", "ubuntu", "noble-20250101", "arm64"}
               ])
    end

    test "applies the os rules after the latest-patch collapse" do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "resolute-20260101"})

      Bob.FakeGitHub.stub_refs("erlang/otp", [
        {"OTP-25.3.2.21", "sha1"},
        {"OTP-26.2.5.21", "sha2"}
      ])

      assert Enum.sort(DockerChecker.expected_erlang_tags()) ==
               Enum.sort([
                 {"26.2.5.21", "ubuntu", "resolute-20260101", "amd64"},
                 {"26.2.5.21", "ubuntu", "resolute-20260101", "arm64"}
               ])
    end
  end

  describe "valid_erlang_build?/3" do
    test "requires openssl 3 support on ubuntu and debian" do
      refute DockerChecker.valid_erlang_build?("24.1", "ubuntu", "noble-20250101")
      assert DockerChecker.valid_erlang_build?("24.2", "ubuntu", "noble-20250101")
      refute DockerChecker.valid_erlang_build?("24.1", "debian", "bookworm-20250101")
      assert DockerChecker.valid_erlang_build?("24.2", "debian", "bookworm-20250101")
    end

    test "requires c23 compatibility on ubuntu resolute" do
      refute DockerChecker.valid_erlang_build?("25.3.2.21", "ubuntu", "resolute-20260101")
      refute DockerChecker.valid_erlang_build?("26.0-rc3", "ubuntu", "resolute-20260101")
      assert DockerChecker.valid_erlang_build?("26.0", "ubuntu", "resolute-20260101")
    end

    test "applies the alpine rules" do
      refute DockerChecker.valid_erlang_build?("20.3", "alpine", "3.22.1")
      refute DockerChecker.valid_erlang_build?("25.3", "alpine", "3.23.5")
      assert DockerChecker.valid_erlang_build?("26.1", "alpine", "3.23.5")
    end
  end

  describe "valid_elixir_build?/5" do
    test "accepts a compatible combination" do
      assert DockerChecker.valid_elixir_build?("1.18.0", "27", "27.0", "ubuntu", "noble-20250101")
    end

    test "rejects an otp major mismatch" do
      refute DockerChecker.valid_elixir_build?("1.18.0", "26", "27.0", "ubuntu", "noble-20250101")
    end

    test "rejects erlang versions elixir is never built for" do
      refute DockerChecker.valid_elixir_build?(
               "1.14.5",
               "26",
               "26.0-rc1",
               "ubuntu",
               "noble-20250101"
             )
    end

    test "rejects elixir versions below 1.10" do
      refute DockerChecker.valid_elixir_build?(
               "1.9.4",
               "26",
               "26.1",
               "debian",
               "bookworm-20250101"
             )
    end

    test "rejects prereleases below 1.12" do
      refute DockerChecker.valid_elixir_build?(
               "1.11.0-rc.0",
               "26",
               "26.1",
               "debian",
               "bookworm-20250101"
             )
    end

    test "rejects combinations the erlang rules reject" do
      refute DockerChecker.valid_elixir_build?("1.18.0", "24", "24.1", "ubuntu", "noble-20250101")
    end
  end

  describe "builds/0" do
    test "finds the latest base-image tag matching each regex" do
      for tag <- ["3.25.0", "3.24.0", "3.23.4", "3.23.5", "3.22.1", "3.21.6"] do
        Repo.insert!(%BaseImageTag{repo: "library/alpine", tag: tag})
      end

      assert DockerChecker.builds()["alpine"] == ["3.25.0", "3.24.0", "3.23.5", "3.22.1"]
    end

    test "yields no versions when base_image_tags is empty" do
      assert DockerChecker.builds()["alpine"] == []
    end

    test "skips debian releases that are out of support" do
      for tag <- [
            "trixie-20250101",
            "trixie-20250101-slim",
            "bookworm-20250101",
            "bookworm-20250101-slim",
            "bullseye-20250101",
            "bullseye-20250101-slim"
          ] do
        Repo.insert!(%BaseImageTag{repo: "library/debian", tag: tag})
      end

      assert DockerChecker.builds()["debian"] == [
               "trixie-20250101",
               "trixie-20250101-slim",
               "bookworm-20250101",
               "bookworm-20250101-slim"
             ]
    end
  end

  describe "expected_elixir_tags/0" do
    test "crosses current-os-version erlang tags with compatible elixir builds" do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha"}])
      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [release("v1.18.0", ["27", "26"])])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      # An erlang tag on a base image that is no longer current contributes nothing.
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20240101", ["arm64"])

      assert Enum.to_list(DockerChecker.expected_elixir_tags()) ==
               [{"1.18.0", "27.0", "ubuntu", "noble-20250101", "amd64"}]
    end

    test "expands only over the latest patch per erlang minor" do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha1"}, {"OTP-27.0.1", "sha2"}])
      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [release("v1.18.0", ["27"])])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0.1-ubuntu-noble-20250101", ["amd64"])
      # An erlang tag that is not the latest patch, e.g. built on user request,
      # contributes nothing.
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])

      assert Enum.to_list(DockerChecker.expected_elixir_tags()) ==
               [{"1.18.0", "27.0.1", "ubuntu", "noble-20250101", "amd64"}]
    end

    test "expands only over the latest elixir build per minor and otp major" do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha"}])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27"]),
        release("v1.18.4", ["27"])
      ])

      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])

      assert Enum.to_list(DockerChecker.expected_elixir_tags()) ==
               [{"1.18.4", "27.0", "ubuntu", "noble-20250101", "amd64"}]
    end
  end

  describe "elixir/0" do
    setup do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha"}])
      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [release("v1.18.0", ["27"])])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      :ok
    end

    test "enqueues builds for expected elixir tags missing from the mirror" do
      DockerChecker.elixir()

      assert [%Job{module_key: {Bob.Job.BuildDockerElixir, "amd64"}, args: args}] = Repo.all(Job)
      assert args == ["1.18.0", "27.0", "ubuntu", "noble-20250101"]
    end

    test "does not enqueue elixir tags that are already built" do
      Artifacts.add_docker_tag(
        "hexpm/elixir-amd64",
        "1.18.0-erlang-27.0-ubuntu-noble-20250101",
        ["amd64"]
      )

      DockerChecker.elixir()

      assert Repo.all(Job) == []
    end
  end

  describe "run(:elixir, erlang, os, os_version, arch)" do
    setup do
      insert_base_image("library/ubuntu", "noble-20250101", 60)
      insert_base_image("library/ubuntu", "noble-20240101", 400)
      insert_base_image("library/alpine", "3.22.1", 2)

      Bob.FakeGitHub.stub_refs("erlang/otp", [
        {"OTP-27.0", "sha1"},
        {"OTP-27.0.1", "sha2"},
        {"OTP-26.2", "sha3"},
        {"OTP-19.3", "sha4"}
      ])

      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-27.0.1", days_ago_iso(1)),
        otp_release("OTP-26.2", days_ago_iso(400)),
        otp_release("OTP-19.3", days_ago_iso(400))
      ])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.19.0", ["27", "26"], days_ago_iso(2)),
        release("v1.18.0", ["27", "26"], days_ago_iso(100)),
        release("v1.17.3", ["27", "26"], days_ago_iso(300))
      ])

      erlang_tags = [
        {"27.0.1", "ubuntu", "noble-20250101", "amd64"},
        {"27.0.1", "ubuntu", "noble-20250101", "arm64"},
        {"27.0", "ubuntu", "noble-20250101", "amd64"},
        {"26.2", "ubuntu", "noble-20250101", "amd64"},
        {"26.2", "ubuntu", "noble-20240101", "amd64"},
        {"26.2", "alpine", "3.22.1", "arm64"},
        {"19.3", "ubuntu", "noble-20250101", "amd64"}
      ]

      for {erlang, os, os_version, arch} <- erlang_tags do
        Artifacts.add_docker_tag("hexpm/erlang-#{arch}", "#{erlang}-#{os}-#{os_version}", [arch])
      end

      Artifacts.add_docker_tag(
        "hexpm/elixir-amd64",
        "1.18.0-erlang-27.0.1-ubuntu-noble-20250101",
        ["amd64"]
      )

      %{erlang_tags: erlang_tags}
    end

    test "queues only the missing elixir builds for that erlang tag" do
      DockerChecker.run(:elixir, "27.0.1", "ubuntu", "noble-20250101", "amd64")

      assert queued_jobs() == [
               {{Bob.Job.BuildDockerElixir, "amd64"},
                ["1.17.3", "27.0.1", "ubuntu", "noble-20250101"]},
               {{Bob.Job.BuildDockerElixir, "amd64"},
                ["1.19.0", "27.0.1", "ubuntu", "noble-20250101"]}
             ]
    end

    test "queues what elixir/0 queues for each erlang tag", %{erlang_tags: erlang_tags} do
      DockerChecker.elixir()
      full = queued_jobs()
      Repo.delete_all(Job)

      per_tag =
        Enum.flat_map(erlang_tags, fn {erlang, os, os_version, arch} = erlang_tag ->
          DockerChecker.run(:elixir, erlang, os, os_version, arch)
          jobs = queued_jobs()
          Repo.delete_all(Job)

          assert jobs ==
                   Enum.filter(full, fn {{_module, job_arch}, [_elixir | job_erlang_tag]} ->
                     List.to_tuple(job_erlang_tag ++ [job_arch]) == erlang_tag
                   end)

          jobs
        end)

      assert full != []
      assert Enum.sort(per_tag) == full
    end
  end

  describe "run(:elixir, erlang, os, os_version, arch) GitHub caching" do
    setup do
      insert_base_image("library/ubuntu", "noble-20250101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha1"}, {"OTP-27.0.1", "sha2"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", days_ago_iso(1))])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27", "28"], days_ago_iso(100))
      ])

      for arch <- ["amd64", "arm64"] do
        Artifacts.add_docker_tag("hexpm/erlang-#{arch}", "27.0.1-ubuntu-noble-20250101", [arch])
      end

      DockerChecker.elixir()
      Repo.delete_all(Job)
      :ok
    end

    test "reuses the cached GitHub data" do
      calls = Bob.FakeGitHub.calls()

      DockerChecker.run(:elixir, "27.0.1", "ubuntu", "noble-20250101", "arm64")

      assert queued_jobs() == [
               {{Bob.Job.BuildDockerElixir, "arm64"},
                ["1.18.0", "27.0.1", "ubuntu", "noble-20250101"]}
             ]

      assert Bob.FakeGitHub.calls() == calls
    end

    test "the scheduled check refetches the GitHub data" do
      calls = Bob.FakeGitHub.calls()

      DockerChecker.run()

      assert Enum.sort(Enum.drop(Bob.FakeGitHub.calls(), length(calls))) == [
               {:fetch_recent_releases, "elixir-lang/elixir"},
               {:fetch_repo_refs, "erlang/otp"},
               {:fetch_repo_releases, "elixir-lang/elixir"},
               {:fetch_repo_releases, "erlang/otp"}
             ]
    end

    test "refetches the OTP refs and releases when the reported version is missing from the cached refs" do
      published_at = days_ago_iso(1)

      Bob.FakeGitHub.stub_refs("erlang/otp", [
        {"OTP-27.0", "sha1"},
        {"OTP-27.0.1", "sha2"},
        {"OTP-28.0", "sha3"}
      ])

      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-28.0", published_at),
        otp_release("OTP-27.0.1", days_ago_iso(1))
      ])

      Artifacts.add_docker_tag("hexpm/erlang-amd64", "28.0-ubuntu-noble-20250101", ["amd64"])
      calls = Bob.FakeGitHub.calls()

      DockerChecker.run(:elixir, "28.0", "ubuntu", "noble-20250101", "amd64")

      assert [%Job{module_key: {Bob.Job.BuildDockerElixir, "amd64"}} = job] = Repo.all(Job)
      assert job.args == ["1.18.0", "28.0", "ubuntu", "noble-20250101"]
      {:ok, released_at, _offset} = DateTime.from_iso8601(published_at)
      assert hd(job.release_order) == DateTime.to_unix(released_at)

      assert Enum.drop(Bob.FakeGitHub.calls(), length(calls)) == [
               {:fetch_repo_refs, "erlang/otp"},
               {:fetch_repo_releases, "erlang/otp"}
             ]
    end

    test "a superseded patch in the cached refs fetches nothing and queues nothing" do
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      calls = Bob.FakeGitHub.calls()

      DockerChecker.run(:elixir, "27.0", "ubuntu", "noble-20250101", "amd64")

      assert Repo.all(Job) == []
      assert Bob.FakeGitHub.calls() == calls
    end
  end

  describe "build freshness" do
    test "erlang/0 skips combos whose components were all released long ago" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", days_ago_iso(60))])

      DockerChecker.erlang()

      assert Repo.all(Job) == []
    end

    test "erlang/0 builds when the OTP version was released recently" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", days_ago_iso(2))])

      DockerChecker.erlang()

      assert Enum.count(Repo.all(Job)) == 2
    end

    test "erlang/0 builds an OTP version that has a tag and no release" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [])

      DockerChecker.erlang()

      assert Enum.count(Repo.all(Job)) == 2
    end

    test "run(:elixir, ...) builds every Elixir version on an OTP version missing from the cached releases" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27"], days_ago_iso(100)),
        release("v1.17.3", ["27"], days_ago_iso(300))
      ])

      DockerChecker.elixir()
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", now_iso())])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0.1-ubuntu-noble-20240101", ["amd64"])

      DockerChecker.run(:elixir, "27.0.1", "ubuntu", "noble-20240101", "amd64")

      assert queued_jobs() == [
               {{Bob.Job.BuildDockerElixir, "amd64"},
                ["1.17.3", "27.0.1", "ubuntu", "noble-20240101"]},
               {{Bob.Job.BuildDockerElixir, "amd64"},
                ["1.18.0", "27.0.1", "ubuntu", "noble-20240101"]}
             ]
    end

    test "erlang/0 queues the most recently released OTP first" do
      insert_base_image("library/ubuntu", "noble-20250601", 2)

      Bob.FakeGitHub.stub_refs("erlang/otp", [
        {"OTP-25.3.2.21", "sha1"},
        {"OTP-28.0.1", "sha2"},
        {"OTP-27.3.4.5", "sha3"},
        {"OTP-26.2.5.21", "sha4"}
      ])

      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-27.3.4.5", days_ago_iso(1)),
        otp_release("OTP-28.0.1", days_ago_iso(100)),
        otp_release("OTP-25.3.2.21", days_ago_iso(400))
      ])

      DockerChecker.erlang()

      claimed =
        for _ <- 1..4 do
          {:ok, {_id, [erlang, "ubuntu", "noble-20250601"]}} =
            Bob.Queue.start({Bob.Job.BuildDockerErlang, "amd64"})

          erlang
        end

      assert claimed == ["27.3.4.5", "28.0.1", "25.3.2.21", "26.2.5.21"]
    end

    test "elixir/0 queues builds by the newer of their elixir and erlang release" do
      insert_base_image("library/ubuntu", "noble-20250601", 2)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha1"}, {"OTP-26.2", "sha2"}])

      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-27.0", days_ago_iso(1)),
        otp_release("OTP-26.2", days_ago_iso(400))
      ])

      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250601", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "26.2-ubuntu-noble-20250601", ["amd64"])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27", "26"], days_ago_iso(100)),
        release("v1.17.3", ["27", "26"], days_ago_iso(300))
      ])

      DockerChecker.elixir()

      claimed =
        for _ <- 1..4 do
          {:ok, {_id, [elixir, erlang, "ubuntu", "noble-20250601"]}} =
            Bob.Queue.start({Bob.Job.BuildDockerElixir, "amd64"})

          {elixir, erlang}
        end

      assert claimed == [
               {"1.18.0", "27.0"},
               {"1.17.3", "27.0"},
               {"1.18.0", "26.2"},
               {"1.17.3", "26.2"}
             ]
    end

    test "erlang/0 breaks a tie on the OTP release with the newer base image" do
      insert_base_image("library/ubuntu", "jammy-20250101", 10)
      insert_base_image("library/ubuntu", "noble-20250601", 2)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", days_ago_iso(1))])

      DockerChecker.erlang()

      assert {:ok, {_id, ["27.0.1", "ubuntu", "noble-20250601"]}} =
               Bob.Queue.start({Bob.Job.BuildDockerErlang, "amd64"})

      assert {:ok, {_id, ["27.0.1", "ubuntu", "jammy-20250101"]}} =
               Bob.Queue.start({Bob.Job.BuildDockerErlang, "amd64"})
    end

    test "dates manually queued builds like checker builds" do
      Bob.FakeGitHub.stub_releases("erlang/otp", [
        otp_release("OTP-27.0", "2026-01-10T00:00:00Z"),
        otp_release("OTP-25.3.2.21", "2025-06-01T00:00:00Z")
      ])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27"], "2026-03-01T00:00:00Z")
      ])

      %BaseImageTag{} =
        Repo.insert!(%BaseImageTag{
          repo: "library/ubuntu",
          tag: "noble-20250601",
          inserted_at: ~U[2026-06-02 00:00:00.000000Z],
          updated_at: ~U[2026-06-02 00:00:00.000000Z]
        })

      Bob.build_docker_erlang("25.3.2.21", "ubuntu", "noble-20250601", "amd64")
      Bob.build_docker_elixir("1.18.0", "27.0", "ubuntu", "noble-20250601", "amd64")

      jobs = Repo.all(Job) |> Enum.map(&{&1.module_key, &1.release_order}) |> Enum.sort()

      assert jobs == [
               {Bob.Job.BuildDockerElixir,
                Enum.map(
                  [~U[2026-03-01 00:00:00Z], ~U[2026-01-10 00:00:00Z], ~U[2026-06-02 00:00:00Z]],
                  &DateTime.to_unix/1
                )},
               {Bob.Job.BuildDockerErlang,
                Enum.map(
                  [~U[2025-06-01 00:00:00Z], ~U[2026-06-02 00:00:00Z]],
                  &DateTime.to_unix/1
                )}
             ]
    end

    test "erlang/0 builds when the base image is recent even for an old OTP" do
      insert_base_image("library/ubuntu", "noble-20250601", 2)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0.1", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0.1", days_ago_iso(400))])

      DockerChecker.erlang()

      assert Enum.count(Repo.all(Job)) == 2
    end

    test "elixir/0 builds when the Elixir version was released recently" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0", days_ago_iso(400))])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20240101", ["amd64"])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27"], days_ago_iso(2))
      ])

      DockerChecker.elixir()

      assert [%Job{module_key: {Bob.Job.BuildDockerElixir, "amd64"}}] = Repo.all(Job)
    end

    test "elixir/0 skips when every component is old" do
      insert_base_image("library/ubuntu", "noble-20240101", 60)
      Bob.FakeGitHub.stub_refs("erlang/otp", [{"OTP-27.0", "sha"}])
      Bob.FakeGitHub.stub_releases("erlang/otp", [otp_release("OTP-27.0", days_ago_iso(400))])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20240101", ["amd64"])

      Bob.FakeGitHub.stub_releases("elixir-lang/elixir", [
        release("v1.18.0", ["27"], days_ago_iso(400))
      ])

      DockerChecker.elixir()

      assert Repo.all(Job) == []
    end
  end

  describe "requests/0" do
    setup do
      Repo.insert!(%BaseImageTag{repo: "library/ubuntu", tag: "noble-20250101"})
      :ok
    end

    test "enqueues missing builds and keeps the request pending" do
      request = insert_request(kind: "erlang", erlang: "27.0")

      DockerChecker.requests()

      assert Enum.count(Repo.all(Job)) == 2
      assert Repo.reload!(request).state == "pending"
    end

    test "enqueues the manifest once the erlang archs are built" do
      request = insert_request(kind: "erlang", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])

      DockerChecker.requests()

      assert [%Job{module_key: Bob.Job.DockerManifest, args: args}] = Repo.all(Job)
      assert args == ["erlang", {"27.0", "ubuntu", "noble-20250101"}]
      assert Repo.reload!(request).state == "pending"
    end

    test "completes an erlang request once the manifest spans both archs" do
      request = insert_request(kind: "erlang", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])
      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20250101", ["amd64", "arm64"])

      DockerChecker.requests()

      assert Repo.all(Job) == []
      assert Repo.reload!(request).state == "completed"
    end

    test "keeps an erlang request pending while the manifest covers one arch" do
      request = insert_request(kind: "erlang", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])
      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20250101", ["amd64"])

      DockerChecker.requests()

      assert [%Job{module_key: Bob.Job.DockerManifest}] = Repo.all(Job)
      assert Repo.reload!(request).state == "pending"
    end

    test "stages an elixir request through the erlang base build" do
      request = insert_request(kind: "elixir", elixir: "1.18.0", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])

      DockerChecker.requests()

      jobs = Repo.all(Job) |> Enum.map(&{&1.module_key, &1.args}) |> Enum.sort()

      assert jobs ==
               Enum.sort([
                 {{Bob.Job.BuildDockerElixir, "amd64"},
                  ["1.18.0", "27.0", "ubuntu", "noble-20250101"]},
                 {{Bob.Job.BuildDockerErlang, "arm64"}, ["27.0", "ubuntu", "noble-20250101"]}
               ])

      assert Repo.reload!(request).state == "pending"
    end

    test "queues request builds at request priority" do
      insert_request(kind: "elixir", elixir: "1.18.0", erlang: "27.0")

      DockerChecker.requests()

      assert [%Job{priority: 1}, %Job{priority: 1}] = Repo.all(Job)
    end

    test "raises the elixir build of a request above a queued normal build" do
      insert_request(kind: "elixir", elixir: "1.18.0", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])

      Bob.Queue.add(
        {Bob.Job.BuildDockerElixir, "amd64"},
        ["1.18.0", "27.0", "ubuntu", "noble-20250101"]
      )

      DockerChecker.requests()

      jobs = Repo.all(Job) |> Enum.map(&{&1.module_key, &1.priority}) |> Enum.sort()

      assert jobs ==
               Enum.sort([
                 {{Bob.Job.BuildDockerElixir, "amd64"}, 1},
                 {{Bob.Job.BuildDockerErlang, "arm64"}, 1}
               ])
    end

    test "completes an elixir request once the manifest spans both archs" do
      request = insert_request(kind: "elixir", elixir: "1.18.0", erlang: "27.0")
      tag = "1.18.0-erlang-27.0-ubuntu-noble-20250101"

      Artifacts.add_docker_tag("hexpm/elixir-amd64", tag, ["amd64"])
      Artifacts.add_docker_tag("hexpm/elixir-arm64", tag, ["arm64"])
      Artifacts.add_docker_tag("hexpm/elixir", tag, ["amd64", "arm64"])

      DockerChecker.requests()

      assert Repo.all(Job) == []
      assert Repo.reload!(request).state == "completed"
    end

    test "enqueues the manifest once the elixir archs are built" do
      request = insert_request(kind: "elixir", elixir: "1.18.0", erlang: "27.0")
      tag = "1.18.0-erlang-27.0-ubuntu-noble-20250101"

      Artifacts.add_docker_tag("hexpm/elixir-amd64", tag, ["amd64"])
      Artifacts.add_docker_tag("hexpm/elixir-arm64", tag, ["arm64"])

      DockerChecker.requests()

      assert [%Job{module_key: Bob.Job.DockerManifest, args: args}] = Repo.all(Job)
      assert args == ["elixir", {"1.18.0", "27.0", "ubuntu", "noble-20250101"}]
      assert Repo.reload!(request).state == "pending"
    end

    test "expires requests whose os_version is no longer current" do
      request = insert_request(kind: "erlang", erlang: "27.0", os_version: "noble-20240101")

      DockerChecker.requests()

      assert Repo.all(Job) == []
      assert Repo.reload!(request).state == "expired"
    end

    test "completes a fully built request even when its os_version rotated out" do
      request = insert_request(kind: "erlang", erlang: "27.0", os_version: "noble-20240101")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20240101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20240101", ["arm64"])

      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20240101", [
        "amd64",
        "arm64"
      ])

      DockerChecker.requests()

      # The request backs a permanent reservation; expiring it would lift the
      # reservation and expose the built image to cleanup.
      assert Repo.all(Job) == []
      assert Repo.reload!(request).state == "completed"
    end

    test "completes a fully built request even past the ttl" do
      request = insert_request(kind: "erlang", erlang: "27.0")
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])

      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20250101", [
        "amd64",
        "arm64"
      ])

      request
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -15, :day))
      |> Repo.update!()

      DockerChecker.requests()

      assert Repo.reload!(request).state == "completed"
    end

    test "expires requests that never completed within the ttl" do
      request = insert_request(kind: "erlang", erlang: "27.0")

      request
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -15, :day))
      |> Repo.update!()

      DockerChecker.requests()

      assert Repo.all(Job) == []
      assert Repo.reload!(request).state == "expired"
    end

    test "does not duplicate jobs already queued" do
      insert_request(kind: "erlang", erlang: "27.0")

      DockerChecker.requests()
      DockerChecker.requests()

      assert Enum.count(Repo.all(Job)) == 2
    end

    defp insert_request(attrs) do
      attrs =
        Enum.into(attrs, %{
          username: "eric",
          os: "ubuntu",
          os_version: "noble-20250101",
          builds_count: 2
        })

      {:ok, request} = Bob.BuildRequests.create(attrs)
      request
    end
  end

  defp release(tag_name, otp_majors, published_at \\ now_iso()) do
    assets =
      Enum.map(otp_majors, fn
        "exe-" <> otp -> %{"name" => "elixir-otp-#{otp}.exe"}
        otp -> %{"name" => "elixir-otp-#{otp}.zip"}
      end)

    %{"tag_name" => tag_name, "assets" => assets, "published_at" => published_at}
  end

  defp otp_release(tag_name, published_at) do
    %{"tag_name" => tag_name, "published_at" => published_at}
  end

  defp queued_jobs() do
    Job
    |> Repo.all()
    |> Enum.map(&{&1.module_key, &1.args})
    |> Enum.sort()
  end

  defp now_iso(), do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp days_ago_iso(days) do
    DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.to_iso8601()
  end

  defp insert_base_image(repo, tag, days_old) do
    %BaseImageTag{repo: repo, tag: tag}
    |> Repo.insert!()
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -days_old, :day))
    |> Repo.update!()
  end

  describe "manifest/0" do
    test "re-enqueues a manifest left unpublished by an unreadable tag" do
      tag = "27.0-ubuntu-noble-20250101"
      Artifacts.add_docker_tag("hexpm/erlang-amd64", tag, ["amd64"])
      DockerChecker.manifest()
      assert {:ok, {id, args}} = Bob.Queue.start(Bob.Job.DockerManifest)

      assert Bob.Job.DockerManifest.get_archs("erlang", tag, fn _, _ -> :unreadable end) ==
               {:unreadable, "amd64"}

      Bob.Queue.success(id)

      DockerChecker.manifest()
      assert {:ok, {next_id, ^args}} = Bob.Queue.start(Bob.Job.DockerManifest)
      refute next_id == id
    end

    test "enqueues manifest jobs for per-arch tags missing from the manifest repo" do
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])

      Artifacts.add_docker_tag(
        "hexpm/elixir-amd64",
        "1.18.0-erlang-27.0-ubuntu-noble-20250101",
        ["amd64"]
      )

      DockerChecker.manifest()

      jobs = Repo.all(Job) |> Enum.map(&{&1.module_key, &1.args}) |> Enum.sort()

      assert jobs ==
               Enum.sort([
                 {Bob.Job.DockerManifest, ["erlang", {"27.0", "ubuntu", "noble-20250101"}]},
                 {Bob.Job.DockerManifest,
                  ["elixir", {"1.18.0", "27.0", "ubuntu", "noble-20250101"}]}
               ])
    end

    test "does not enqueue when the manifest already covers the built archs" do
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])
      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20250101", ["amd64", "arm64"])

      DockerChecker.manifest()

      assert Repo.all(Job) == []
    end

    test "enqueues when the manifest lacks one of the built archs" do
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-arm64", "27.0-ubuntu-noble-20250101", ["arm64"])
      Artifacts.add_docker_tag("hexpm/erlang", "27.0-ubuntu-noble-20250101", ["amd64"])

      DockerChecker.manifest()

      assert [%Job{module_key: Bob.Job.DockerManifest, args: args}] = Repo.all(Job)
      assert args == ["erlang", {"27.0", "ubuntu", "noble-20250101"}]
    end

    test "skips per-arch tags that cannot be parsed instead of crashing" do
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "latest", ["amd64"])
      Artifacts.add_docker_tag("hexpm/erlang-amd64", "27.0-ubuntu-noble-20250101", ["amd64"])

      log = capture_log(fn -> DockerChecker.manifest() end)

      assert log =~ "latest"
      assert [%Job{module_key: Bob.Job.DockerManifest, args: args}] = Repo.all(Job)
      assert args == ["erlang", {"27.0", "ubuntu", "noble-20250101"}]
    end
  end
end
