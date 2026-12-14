defmodule Bob.Job.DockerChecker do
  require Logger

  @erlang_tag_regex ~r"^(.+)-(alpine|ubuntu|debian)-(.+)$"
  @elixir_tag_regex ~r"^(.+)-erlang-(.+)-(alpine|ubuntu|debian)-(.+)$"
  @elixir_release_asset_regex ~r"^elixir-otp-(\d+)\.zip$"

  @archs ["amd64", "arm64"]
  @erlang_arch_repos Enum.map(@archs, &"hexpm/erlang-#{&1}")

  def builds() do
    [
      {"alpine",
       [
         ~r/^3\.25\.\d+$/,
         ~r/^3\.24\.\d+$/,
         ~r/^3\.23\.\d+$/,
         ~r/^3\.22\.\d+$/,
         ~r/^3\.21\.\d+$/
       ]},
      {"ubuntu",
       [
         # 26.04
         ~r/^resolute-\d{8}(\.\d)?$/,
         # 24.04
         ~r/^noble-\d{8}(\.\d)?$/,
         # 22.04
         ~r/^jammy-\d{8}$/
       ]},
      {"debian",
       [
         # 13
         ~r/^trixie-\d{8}$/,
         ~r/^trixie-\d{8}-slim$/,
         # 12
         ~r/^bookworm-\d{8}$/,
         ~r/^bookworm-\d{8}-slim$/
       ]}
    ]
    |> Map.new(fn {repo, regexes} -> {repo, tags(repo, regexes)} end)
  end

  @doc "The base-image os_versions the build matrix currently targets."
  def current_os_versions(), do: os_versions(builds())

  defp os_versions(builds), do: builds |> Map.values() |> List.flatten()

  defp tags(repo, regexes) do
    tags =
      ("library/" <> repo)
      |> Bob.Artifacts.base_image_tags()
      |> Enum.sort(&(&1 >= &2))

    regexes
    |> Enum.map(fn regex -> Enum.find(tags, &(&1 =~ regex)) end)
    |> Enum.reject(&is_nil/1)
  end

  def run() do
    delete_cached_github("erlang/otp")
    delete_cached_github("elixir-lang/elixir")
    erlang()
    elixir()
    requests()
    manifest()
  end

  def run(:erlang), do: erlang()
  def run(:elixir), do: elixir()
  def run(:requests), do: requests()
  def run(:manifest), do: manifest()

  def run(:elixir, erlang, os, os_version, arch), do: elixir(erlang, os, os_version, arch)

  def priority(), do: 1
  def weight(), do: 1
  def concurrency(), do: :shared

  def erlang() do
    recent_os = recent_base_image_versions()
    recent_erlang? = recent_erlang?()

    expected_erlang_tags()
    |> Enum.filter(fn {erlang, os, os_version, _arch} ->
      MapSet.member?(recent_os, {os, os_version}) or recent_erlang?.(erlang)
    end)
    |> Enum.group_by(fn {_erlang, _os, _os_version, arch} -> arch end)
    |> Enum.flat_map(fn {arch, expected} ->
      present =
        Bob.Artifacts.docker_tags_present(
          "hexpm/erlang-#{arch}",
          Enum.map(expected, &erlang_tag_name/1)
        )

      Enum.reject(expected, &MapSet.member?(present, erlang_tag_name(&1)))
    end)
    |> Enum.map(fn {erlang, os, os_version, arch} ->
      {{Bob.Job.BuildDockerErlang, arch}, [erlang, os, os_version]}
    end)
    |> Bob.Queue.add_many()
  end

  defp erlang_tag_name({erlang, os, os_version, _arch}), do: "#{erlang}-#{os}-#{os_version}"

  def expected_erlang_tags() do
    refs = latest_erlang_refs(erlang_refs())

    Stream.flat_map(builds(), fn {os, os_versions} ->
      Stream.flat_map(refs, fn ref ->
        if build_erlang_ref?(os, ref) do
          Stream.flat_map(os_versions, fn os_version ->
            if build_erlang_ref?(os, os_version, ref) do
              "OTP-" <> erlang = ref
              Enum.map(@archs, fn arch -> {erlang, os, os_version, arch} end)
            else
              []
            end
          end)
        else
          []
        end
      end)
    end)
  end

  def archs(), do: @archs

  @doc "Splits an Erlang image tag into `{erlang, os, os_version}`."
  def parse_erlang_tag(tag) do
    case Regex.run(@erlang_tag_regex, tag, capture: :all_but_first) do
      [erlang, os, os_version] -> {:ok, {erlang, os, os_version}}
      nil -> :error
    end
  end

  def erlang_versions() do
    Enum.map(erlang_refs(), fn "OTP-" <> version -> version end)
  end

  # Whether the build rules allow this erlang/os/os_version combination on all archs.
  def valid_erlang_build?(erlang, os, os_version) do
    ref = "OTP-" <> erlang

    build_erlang_ref?(os, ref) and build_erlang_ref?(os, os_version, ref)
  end

  defp build_erlang_ref?(_os, "OTP-18.0-rc2"), do: false

  defp build_erlang_ref?("alpine", "OTP-17" <> _), do: false
  defp build_erlang_ref?("alpine", "OTP-18" <> _), do: false
  defp build_erlang_ref?("alpine", "OTP-19" <> _), do: false
  defp build_erlang_ref?("alpine", "OTP-20" <> _), do: false
  defp build_erlang_ref?("alpine", "OTP-" <> version), do: build_alpine?(version)
  defp build_erlang_ref?(_os, "OTP-" <> _), do: true
  defp build_erlang_ref?(_os, _ref), do: false

  defp build_erlang_ref?("alpine", os_ver, "OTP-" <> ver), do: build_alpine?(os_ver, ver)
  defp build_erlang_ref?("debian", "buster-" <> _, "OTP-1" <> _), do: false

  defp build_erlang_ref?("debian", "trixie-" <> _, "OTP-" <> version),
    do: build_openssl_3?(version)

  defp build_erlang_ref?("debian", "bookworm-" <> _, "OTP-" <> version),
    do: build_openssl_3?(version)

  defp build_erlang_ref?("ubuntu", "jammy-" <> _, "OTP-" <> version),
    do: build_openssl_3?(version)

  defp build_erlang_ref?("ubuntu", "noble-" <> _, "OTP-" <> version),
    do: build_openssl_3?(version)

  defp build_erlang_ref?("ubuntu", "resolute-" <> _, "OTP-" <> version),
    do: build_ubuntu_26?(version)

  defp build_erlang_ref?(_os, _os_version, _ref), do: true

  defp build_alpine?(version) do
    version = parse_otp_ref(version)

    cond do
      version >= [21] and version < [22] ->
        not (version >= [21, 3] and version <= [21, 3, 8, 19])

      version >= [22, 3] and version < [23] ->
        true

      version >= [23] ->
        true

      true ->
        false
    end
  end

  defp build_alpine?(alpine_version, erlang_version_string) do
    alpine_version = version_to_list(alpine_version)
    erlang_version = parse_otp_ref(erlang_version_string)

    cond do
      alpine_version >= [3, 23] ->
        erlang_version >= [26] and not String.starts_with?(erlang_version_string, "26.0-rc")

      alpine_version >= [3, 17] ->
        build_openssl_3?(erlang_version)

      alpine_version >= [3, 14] ->
        erlang_version >= [23, 2, 2]

      true ->
        true
    end
  end

  defp build_openssl_3?(erlang_version) when is_list(erlang_version) do
    erlang_version >= [24, 2]
  end

  defp build_openssl_3?(erlang_version) do
    erlang_version = parse_otp_ref(erlang_version)
    build_openssl_3?(erlang_version)
  end

  defp build_ubuntu_26?(erlang_version) do
    dev_version? = String.contains?(erlang_version, "-")

    # C23 compatibility (`bool` keyword)
    case parse_otp_ref(erlang_version) do
      [26, 0] ->
        not dev_version?

      version ->
        version >= [26, 0]
    end
  end

  defp parse_otp_ref("OTP-" <> version), do: parse_otp_ref(version)

  defp parse_otp_ref(ref) do
    ref
    |> String.split("-")
    |> hd()
    |> version_to_list()
  end

  defp version_to_list(version) do
    version
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
  end

  defp erlang_refs() do
    {:repo_refs, "erlang/otp"}
    |> cached_github(fn -> github().fetch_repo_refs("erlang/otp") end)
    |> Enum.map(fn {ref_name, _ref} -> ref_name end)
    |> Enum.filter(&String.starts_with?(&1, "OTP-"))
    |> Enum.sort(&(cmp_erlang_tags(&1, &2) != :lt))
  end

  defp github(), do: Application.get_env(:bob, :github, Bob.GitHub)

  # The raw GitHub responses are cached for one schedule period. run/0 deletes
  # them before each scheduled check, so the check works from fresh data and
  # its erlang() and elixir() share one fetch, while elixir/4, which runs once
  # per reported Erlang image, reuses that fetch until the next check.
  @github_cache_ttl 15 * 60

  @base_image_dates_ttl 60

  defp cached_github(key, fun) do
    Bob.Cache.fetch({__MODULE__, key}, @github_cache_ttl, fun)
  end

  defp delete_cached_github(repo) do
    for kind <- [:repo_refs, :repo_releases, :recent_releases, :release_dates] do
      Bob.Cache.delete({__MODULE__, {kind, repo}})
    end

    :ok
  end

  # Auto-builds only fire when the image's base image, OTP or Elixir was
  # released within this window. Keep Bob.DockerCleanup.per_arch_max_age_days/0
  # >= this, or cleanup deletes tags this pass still expects.
  @build_freshness_days 30

  defp freshness_cutoff() do
    DateTime.add(DateTime.utc_now(), -@build_freshness_days, :day)
  end

  defp recent_base_image_versions() do
    Bob.Artifacts.recent_base_image_versions(freshness_cutoff())
  end

  # An OTP version missing from the cached releases was published after they
  # were fetched, or has a tag and no release yet, so it is recent.
  defp recent_erlang?() do
    cutoff = freshness_cutoff()
    released_at = release_dates("erlang/otp", "OTP-")

    fn erlang ->
      case Map.fetch(released_at, erlang) do
        {:ok, datetime} -> DateTime.compare(datetime, cutoff) != :lt
        :error -> true
      end
    end
  end

  defp recent_elixir_versions() do
    cutoff = freshness_cutoff()

    {:recent_releases, "elixir-lang/elixir"}
    |> cached_github(fn -> github().fetch_recent_releases("elixir-lang/elixir") end)
    |> Enum.flat_map(fn
      %{"tag_name" => "v" <> version, "published_at" => published_at} ->
        if release_recent?(published_at, cutoff), do: [version], else: []

      _other ->
        []
    end)
    |> MapSet.new()
  end

  defp release_recent?(published_at, cutoff) when is_binary(published_at) do
    case DateTime.from_iso8601(published_at) do
      {:ok, datetime, _offset} -> DateTime.compare(datetime, cutoff) != :lt
      _error -> false
    end
  end

  defp release_recent?(_published_at, _cutoff), do: false

  # Keeps only the newest ref per OTP major.minor line. Stable releases rank
  # above prereleases within a line, so RCs drop out once a stable lands.
  # Selection happens before the per-OS filters: a line whose newest ref an OS
  # rule rejects gets no older fallback.
  def latest_erlang_refs(refs) do
    refs
    |> Enum.sort(&(cmp_erlang_tags(&1, &2) != :lt))
    |> Enum.uniq_by(fn "OTP-" <> version ->
      version |> to_matchable() |> elem(0) |> Enum.take(2)
    end)
  end

  defp latest_erlang_versions() do
    erlang_refs()
    |> latest_erlang_refs()
    |> MapSet.new(fn "OTP-" <> version -> version end)
  end

  defp cmp_erlang_tags("OTP-" <> left, "OTP-" <> right) do
    cmp_erlang_components(to_matchable(left), to_matchable(right))
  end

  defp cmp_erlang_components({[left | lefts], left_pre}, {[right | rights], right_pre}) do
    cond do
      left > right -> :gt
      left < right -> :lt
      true -> cmp_erlang_components({lefts, left_pre}, {rights, right_pre})
    end
  end

  defp cmp_erlang_components({[], left_pre}, {[], right_pre}) do
    cond do
      left_pre == [] and right_pre != [] -> :gt
      left_pre != [] and right_pre == [] -> :lt
      left_pre > right_pre -> :gt
      left_pre < right_pre -> :lt
      true -> :eq
    end
  end

  defp cmp_erlang_components({[], _left_pre}, {_rights, _right_pre}) do
    :lt
  end

  defp cmp_erlang_components({_lefts, _left_pre}, {[], _right_pre}) do
    :gt
  end

  @doc "When the GitHub release of this OTP version was published, or nil."
  def erlang_released_at(erlang) do
    Map.get(release_dates("erlang/otp", "OTP-"), erlang)
  end

  @doc "When the GitHub release of this Elixir version was published, or nil."
  def elixir_released_at(elixir) do
    Map.get(release_dates("elixir-lang/elixir", "v"), elixir)
  end

  @doc "When Bob first saw this base image tag, or nil."
  def base_image_released_at(os, os_version) do
    dates =
      Bob.Cache.fetch({__MODULE__, :base_image_dates}, @base_image_dates_ttl, fn ->
        Bob.Artifacts.base_image_first_seen()
      end)

    Map.get(dates, {os, os_version})
  end

  defp release_dates(repo, prefix) do
    cached_github({:release_dates, repo}, fn ->
      {:repo_releases, repo}
      |> cached_github(fn -> github().fetch_repo_releases(repo) end)
      |> Enum.flat_map(fn release ->
        with %{"tag_name" => tag_name, "published_at" => published_at} <- release,
             true <- is_binary(tag_name) and String.starts_with?(tag_name, prefix),
             true <- is_binary(published_at),
             {:ok, datetime, _offset} <- DateTime.from_iso8601(published_at) do
          [{String.replace_prefix(tag_name, prefix, ""), DateTime.truncate(datetime, :second)}]
        else
          _other -> []
        end
      end)
      |> Map.new()
    end)
  end

  defp to_matchable(string) do
    destructure [version, pre], String.split(string, "-", parts: 2)

    components =
      version
      |> String.split(".")
      |> Enum.map(&String.to_integer/1)

    {components, pre || []}
  end

  def elixir() do
    queue_missing_elixir_tags(expected_elixir_tags())
  end

  @doc "Queues the missing Elixir builds on top of a single per-arch Erlang tag."
  def elixir(erlang, os, os_version, arch) do
    # Cached OTP refs and releases that predate the reported version would drop
    # its builds or rank them as undated, so refetch them together.
    if ("OTP-" <> erlang) not in erlang_refs() do
      delete_cached_github("erlang/otp")
    end

    {erlang, os, os_version, arch}
    |> elixir_tags_for_erlang_tag(elixir_tag_inputs())
    |> queue_missing_elixir_tags()
  end

  defp queue_missing_elixir_tags(expected) do
    recent_os = recent_base_image_versions()
    recent_erlang? = recent_erlang?()
    recent_elixir = recent_elixir_versions()

    expected
    |> Enum.filter(fn {elixir, erlang, os, os_version, _arch} ->
      MapSet.member?(recent_os, {os, os_version}) or recent_erlang?.(erlang) or
        MapSet.member?(recent_elixir, elixir)
    end)
    |> Enum.group_by(fn {_elixir, _erlang, _os, _os_version, arch} -> arch end)
    |> Enum.flat_map(fn {arch, expected} ->
      present =
        Bob.Artifacts.docker_tags_present(
          "hexpm/elixir-#{arch}",
          Enum.map(expected, &elixir_tag_name/1)
        )

      Enum.reject(expected, &MapSet.member?(present, elixir_tag_name(&1)))
    end)
    |> Enum.map(fn {elixir, erlang, os, os_version, arch} ->
      {{Bob.Job.BuildDockerElixir, arch}, [elixir, erlang, os, os_version]}
    end)
    |> Bob.Queue.add_many()
  end

  defp elixir_tag_name({elixir, erlang, os, os_version, _arch}) do
    "#{elixir}-erlang-#{erlang}-#{os}-#{os_version}"
  end

  def expected_elixir_tags() do
    {builds, _refs, _latest_erlang} = inputs = elixir_tag_inputs()

    Stream.flat_map(current_erlang_tags(builds), &elixir_tags_for_erlang_tag(&1, inputs))
  end

  defp elixir_tag_inputs() do
    builds = builds()
    refs = latest_elixir_builds(elixir_builds())
    latest_erlang = latest_erlang_versions()
    {builds, refs, latest_erlang}
  end

  defp elixir_tags_for_erlang_tag({erlang, os, os_version, erlang_arch}, inputs) do
    {builds, refs, latest_erlang} = inputs

    if MapSet.member?(latest_erlang, erlang) and not skip_elixir_for_erlang?(erlang) and
         os_version in builds[os] do
      Stream.flat_map(refs, fn {"v" <> elixir, otp_major} ->
        if compatible_elixir_and_erlang?(otp_major, erlang) do
          [{elixir, erlang, os, os_version, erlang_arch}]
        else
          []
        end
      end)
    else
      []
    end
  end

  # Erlang per-arch tags scoped to the current base-image os_versions — the
  # only ones expected_elixir_tags/0 can use. Rows returned here always carry
  # search metadata, so the tag is guaranteed to match @erlang_tag_regex.
  defp current_erlang_tags(builds) do
    @erlang_arch_repos
    |> Bob.Artifacts.erlang_tags_for_os_versions(os_versions(builds))
    |> Enum.map(fn {"hexpm/erlang-" <> arch, tag} ->
      [erlang, os, os_version] = Regex.run(@erlang_tag_regex, tag, capture: :all_but_first)
      {erlang, os, os_version, arch}
    end)
  end

  def elixir_builds() do
    {:repo_releases, "elixir-lang/elixir"}
    |> cached_github(fn -> github().fetch_repo_releases("elixir-lang/elixir") end)
    |> Stream.flat_map(&release_elixir_builds/1)
    |> Stream.filter(&build_elixir_ref?/1)
    |> Enum.sort(&cmp_elixir_tags/2)
    |> Enum.reject(fn {"v" <> elixir, _otp} -> skip_elixir?(elixir) end)
  end

  # Whether the build rules allow this elixir build on this exact erlang/os/os_version.
  def valid_elixir_build?(elixir, otp_major, erlang, os, os_version) do
    build_elixir_ref?({"v" <> elixir, otp_major}) and not skip_elixir?(elixir) and
      not skip_elixir_for_erlang?(erlang) and compatible_elixir_and_erlang?(otp_major, erlang) and
      valid_erlang_build?(erlang, os, os_version)
  end

  # Keeps only the newest build per {elixir major.minor, otp major} pair.
  # Stable releases rank above prereleases within a pair.
  def latest_elixir_builds(builds) do
    builds
    |> Enum.sort(&cmp_elixir_tags/2)
    |> Enum.uniq_by(fn {"v" <> elixir, otp} ->
      version = Version.parse!(normalize_version(elixir))
      {version.major, version.minor, otp}
    end)
  end

  defp cmp_elixir_tags({"v" <> elixir_left, otp_left}, {"v" <> elixir_right, otp_right}) do
    case Version.compare(normalize_version(elixir_left), normalize_version(elixir_right)) do
      :gt -> true
      :eq -> otp_left > otp_right
      :lt -> false
    end
  end

  defp build_elixir_ref?({"v0." <> _, _major_otp}), do: false

  defp build_elixir_ref?({"v" <> version, _major_otp}) do
    normalized_version = normalize_version(version)

    case Version.parse(normalized_version) do
      # don't build RCs for < 1.12
      {:ok, %Version{major: 1, minor: minor, pre: pre}} when minor < 12 and pre != [] -> false
      {:ok, %Version{}} -> true
      :error -> false
    end
  end

  defp build_elixir_ref?(_), do: false

  defp normalize_version(version) do
    case String.split(version, ".") do
      [major, minor] -> "#{major}.#{minor}.0"
      [_major, _minor | _rest] -> version
      _ -> version
    end
  end

  defp release_elixir_builds(%{"tag_name" => tag_name, "assets" => assets}) do
    Enum.flat_map(assets, fn %{"name" => name} ->
      case Regex.run(@elixir_release_asset_regex, name, capture: :all_but_first) do
        [otp_major] -> [{tag_name, otp_major}]
        _other -> []
      end
    end)
  end

  defp compatible_elixir_and_erlang?(otp_major, erlang) do
    String.starts_with?(erlang, otp_major <> ".")
  end

  defp skip_elixir_for_erlang?(_erlang = "17." <> _), do: true
  defp skip_elixir_for_erlang?(_erlang = "18." <> _), do: true
  defp skip_elixir_for_erlang?(_erlang = "19." <> _), do: true
  # Missing :code.add_pathsa/2
  defp skip_elixir_for_erlang?(_erlang = "26.0-rc1"), do: true
  defp skip_elixir_for_erlang?(_erlang), do: false

  defp skip_elixir?(elixir) do
    Version.compare(normalize_version(elixir), "1.10.0-0") == :lt
  end

  # Requests that still have no tags after this long are unbuildable; expiring
  # them stops the reconciliation from re-enqueueing doomed jobs forever.
  @request_ttl_days 14

  # User-requested builds are one-time: pinned to the os_version current at
  # request time and reconciled here until every target tag exists. Only
  # requests that still need jobs expire.
  def requests() do
    builds = builds()

    Enum.each(Bob.BuildRequests.pending(), fn request ->
      case request_jobs(request) do
        [] ->
          Bob.BuildRequests.complete(request)

        jobs ->
          cond do
            request.os_version not in Map.get(builds, request.os, []) ->
              Bob.BuildRequests.expire(request)

            DateTime.diff(DateTime.utc_now(), request.inserted_at, :day) >= @request_ttl_days ->
              Bob.BuildRequests.expire(request)

            true ->
              Bob.Queue.add_many(jobs, priority: :request)
          end
      end
    end)
  end

  # A complete manifest means the image users pull already exists, so there is
  # nothing to build even when the per-arch staging tags have been cleaned
  # away — a request for it is satisfied (and reserved) as-is.
  def request_jobs(%{kind: "erlang"} = request) do
    %{erlang: erlang, os: os, os_version: os_version} = request
    tag = "#{erlang}-#{os}-#{os_version}"

    if manifest_complete?("erlang", tag) do
      []
    else
      arch_jobs =
        Enum.flat_map(@archs, fn arch ->
          if tag_present?("hexpm/erlang-#{arch}", tag) do
            []
          else
            [{{Bob.Job.BuildDockerErlang, arch}, [erlang, os, os_version]}]
          end
        end)

      arch_jobs ++ manifest_jobs(arch_jobs, "erlang", {erlang, os, os_version})
    end
  end

  # The elixir image is built FROM the erlang image, and failed jobs are not
  # retried by the queue, so the elixir job is only enqueued once its base tag
  # exists; until then the erlang build is enqueued and the next reconciliation
  # cycle picks the request up again.
  def request_jobs(%{kind: "elixir"} = request) do
    %{elixir: elixir, erlang: erlang, os: os, os_version: os_version} = request
    erlang_tag = "#{erlang}-#{os}-#{os_version}"
    elixir_tag = "#{elixir}-erlang-#{erlang}-#{os}-#{os_version}"

    if manifest_complete?("elixir", elixir_tag) do
      []
    else
      arch_jobs =
        Enum.flat_map(@archs, fn arch ->
          cond do
            tag_present?("hexpm/elixir-#{arch}", elixir_tag) ->
              []

            tag_present?("hexpm/erlang-#{arch}", erlang_tag) ->
              [{{Bob.Job.BuildDockerElixir, arch}, [elixir, erlang, os, os_version]}]

            true ->
              [{{Bob.Job.BuildDockerErlang, arch}, [erlang, os, os_version]}]
          end
        end)

      arch_jobs ++ manifest_jobs(arch_jobs, "elixir", {elixir, erlang, os, os_version})
    end
  end

  # A request is only done once its manifest spans every architecture, so while
  # the per-arch tags are still building we wait, and once they exist we enqueue
  # the manifest ourselves rather than relying solely on manifest/0.
  defp manifest_jobs(pending_arch_jobs, _kind, _key) when pending_arch_jobs != [], do: []
  defp manifest_jobs([], kind, key), do: [{Bob.Job.DockerManifest, [kind, key]}]

  defp manifest_complete?(kind, tag) do
    case Bob.Artifacts.docker_tag_archs("hexpm/#{kind}", tag) do
      nil -> false
      archs -> Enum.all?(@archs, &(&1 in archs))
    end
  end

  defp tag_present?(repo, tag) do
    repo
    |> Bob.Artifacts.docker_tags_present([tag])
    |> MapSet.member?(tag)
  end

  def manifest() do
    check_manifests("erlang")
    check_manifests("elixir")
  end

  # The whole per-arch vs manifest diff runs in Postgres; only mismatched tags
  # (normally none) come back, so just those few need parsing into job args.
  defp check_manifests(kind) do
    "hexpm/#{kind}"
    |> Bob.Artifacts.manifest_mismatches("hexpm/#{kind}-amd64", "hexpm/#{kind}-arm64")
    |> Enum.flat_map(fn {tag, _archs} ->
      case manifest_key(kind, tag) do
        {:ok, key} ->
          [{Bob.Job.DockerManifest, [kind, key]}]

        :error ->
          Logger.error("DOCKER CHECKER skipping unparseable #{kind} tag #{inspect(tag)}")
          []
      end
    end)
    |> Bob.Queue.add_many()
  end

  defp manifest_key("erlang", tag), do: parse_erlang_tag(tag)

  defp manifest_key("elixir", tag) do
    case Regex.run(@elixir_tag_regex, tag, capture: :all_but_first) do
      [elixir, erlang, os, os_version] -> {:ok, {elixir, erlang, os, os_version}}
      nil -> :error
    end
  end
end
