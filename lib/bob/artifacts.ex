defmodule Bob.Artifacts do
  import Ecto.Query

  alias Bob.Repo
  alias Bob.Artifacts.{Artifact, BaseImageTag, DockerTag, DockerTagSearch, DockerTagStaging}
  alias Bob.BuildRequests.BuildRequest

  @builds_txt_lock 4_771_002

  # Each staging row binds seven parameters; Postgres caps a statement at 65535,
  # so a page is inserted in chunks well under that ceiling.
  @staging_chunk 5000

  # Reconcile/backfill rewrites a repo's entire tag set through
  # docker_tags_staging (up to ~1M rows for hexpm/elixir). Queries over that full
  # set can run longer than Postgrex's 15s default, so each passes this timeout
  # explicitly — a transaction's :timeout does not propagate to the queries it
  # wraps.
  @long_query_timeout 5 * 60 * 1000

  @erlang_arch_repos ~w(hexpm/erlang-amd64 hexpm/erlang-arm64)
  @docker_cleanup_per_arch_repos ~w(hexpm/elixir-amd64 hexpm/elixir-arm64) ++ @erlang_arch_repos

  # The CDN purge sleeps 4 seconds between each of its three requests, so it is
  # queued rather than run in the agent's POST /api/artifacts/add.
  def add(attrs) do
    upsert(attrs)
    generate_builds_txt(attrs.arch, attrs.os)
    Bob.Queue.add(Bob.Job.PurgeBuilds, [purge_keys(attrs.arch, attrs.os, attrs.name)])
  end

  def add_docker_tag(repo, tag, archs, built_at \\ DateTime.utc_now()) do
    now = NaiveDateTime.utc_now()
    built_at = dump_utc_datetime(built_at)
    search = DockerTagSearch.metadata(repo, tag)

    Repo.query!(
      """
      INSERT INTO docker_tags (repo, tag, archs, search, built_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $6)
      ON CONFLICT (repo, tag)
      -- archs is taken from the caller, so a manifest that loses one is visible
      -- here. manifest_mismatches/3 reads this row to decide whether the
      -- manifest still spans everything that was built.
      DO UPDATE SET
        archs = EXCLUDED.archs,
        search = EXCLUDED.search,
        built_at = EXCLUDED.built_at,
        updated_at = EXCLUDED.updated_at
      """,
      [repo, tag, archs, search, built_at, now]
    )

    :ok
  end

  @doc """
  Inserts a page of `{tag, archs, built_at}` tuples into the staging table under `token`.

  Reconcile streams Docker Hub a page at a time into staging so the full tag
  list (up to ~1M for hexpm/elixir) is never held in memory and no connection is
  held across the multi-minute fetch. The `token` isolates this run's rows from
  any concurrent reconcile of the same repo; `swap_docker_tags/2` then applies
  them. Cross-page duplicates are tolerated and de-duplicated at swap time.
  """
  def stage_docker_tags(_token, _repo, []), do: :ok

  def stage_docker_tags(token, repo, tag_archs_built_at) do
    now = NaiveDateTime.utc_now()

    tag_archs_built_at
    |> Enum.map(fn {tag, archs, built_at} ->
      %{
        token: token,
        repo: repo,
        tag: tag,
        archs: archs,
        search: DockerTagSearch.metadata(repo, tag),
        built_at: built_at,
        inserted_at: now
      }
    end)
    |> Enum.chunk_every(@staging_chunk)
    |> Enum.each(&Repo.insert_all(DockerTagStaging, &1))

    :ok
  end

  @doc """
  Applies the tags staged under `token` for `repo` to `docker_tags`, in one
  transaction: upsert every staged tag, prune any `docker_tags` row whose tag is
  no longer staged, then drop the staging rows. `DISTINCT ON` collapses any
  duplicate tags Docker Hub returned across pages.

  Only call this once the full fetch succeeded — a partial fetch would prune
  tags that were merely not yet fetched.
  """
  def swap_docker_tags(token, repo) do
    now = NaiveDateTime.utc_now()

    Repo.transaction(
      fn ->
        # Scoped to this transaction. The insert sorts the whole staged set and
        # the delete hashes it, up to ~1M rows for hexpm/elixir, which spills at
        # the 4MB default: a 229MB sort file and 63 hash batches per swap.
        Repo.query!("SET LOCAL work_mem = '256MB'")

        Repo.query!(
          """
          INSERT INTO docker_tags (repo, tag, archs, search, built_at, inserted_at, updated_at)
          SELECT DISTINCT ON (repo, tag) repo, tag, archs, search, built_at, $3, $3
          FROM docker_tags_staging
          WHERE token = $1 AND repo = $2
          ORDER BY repo, tag, built_at DESC
          ON CONFLICT (repo, tag)
          DO UPDATE SET
            archs = EXCLUDED.archs,
            search = EXCLUDED.search,
            built_at = EXCLUDED.built_at,
            updated_at = EXCLUDED.updated_at
          WHERE docker_tags.archs IS DISTINCT FROM EXCLUDED.archs
             OR docker_tags.search IS DISTINCT FROM EXCLUDED.search
             OR docker_tags.built_at IS DISTINCT FROM EXCLUDED.built_at
          """,
          [token, repo, now],
          timeout: @long_query_timeout
        )

        Repo.query!(
          """
          DELETE FROM docker_tags d
          WHERE d.repo = $2
            AND NOT EXISTS (
              SELECT 1 FROM docker_tags_staging s
              WHERE s.token = $1 AND s.repo = d.repo AND s.tag = d.tag
            )
          """,
          [token, repo],
          timeout: @long_query_timeout
        )

        Repo.query!(
          "DELETE FROM docker_tags_staging WHERE token = $1 AND repo = $2",
          [token, repo],
          timeout: @long_query_timeout
        )
      end,
      timeout: @long_query_timeout
    )

    :ok
  end

  @doc """
  Whether any tag is staged under `token` for `repo`. `EXISTS` stops at the
  first matching row via the `(token, repo, tag)` index, so this stays cheap even
  when a full repo (~1M rows) is staged — unlike counting every distinct tag.
  """
  def staged_any?(token, repo) do
    %{rows: [[exists?]]} =
      Repo.query!(
        "SELECT EXISTS(SELECT 1 FROM docker_tags_staging WHERE token = $1 AND repo = $2)",
        [token, repo]
      )

    exists?
  end

  @doc "Number of distinct tags staged under `token` for `repo`."
  def staged_tag_count(token, repo) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(DISTINCT tag) FROM docker_tags_staging WHERE token = $1 AND repo = $2",
        [token, repo],
        timeout: @long_query_timeout
      )

    count
  end

  @doc "Distinct staged tags for `repo` whose arch list covers every arch in `archs`."
  def staged_multi_arch_tags(token, repo, archs) do
    %{rows: rows} =
      Repo.query!(
        "SELECT DISTINCT tag FROM docker_tags_staging WHERE token = $1 AND repo = $2 AND archs @> $3",
        [token, repo, archs],
        timeout: @long_query_timeout
      )

    Enum.map(rows, fn [tag] -> tag end)
  end

  @doc "Drops every staging row for `token` (used when a fetch fails partway)."
  def discard_staging(token) do
    Repo.query!("DELETE FROM docker_tags_staging WHERE token = $1", [token],
      timeout: @long_query_timeout
    )

    :ok
  end

  @doc """
  Deletes staging rows older than `older_than_seconds`, reclaiming rows orphaned
  by a process that died between staging and the swap. The age threshold must
  exceed any single sweep's duration so it never touches an in-flight run.
  """
  def prune_staging(older_than_seconds) do
    cutoff =
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-older_than_seconds, :second)

    %{num_rows: num_rows} =
      Repo.query!("DELETE FROM docker_tags_staging WHERE inserted_at < $1", [cutoff],
        timeout: @long_query_timeout
      )

    num_rows
  end

  def search_artifacts(filters \\ %{}, limit \\ 100, offset \\ 0) do
    filters
    |> artifact_search_query()
    |> order_by([a], desc: a.built_at, desc: a.id)
    |> limit(^limit)
    |> offset(^offset)
    |> Repo.all()
  end

  def count_artifacts(filters \\ %{}) do
    filters
    |> artifact_search_query()
    |> Repo.aggregate(:count, :id)
  end

  def artifact_page(filters, limit, offset) do
    %{
      results: search_artifacts(filters, limit, offset),
      total: count_artifacts(filters)
    }
  end

  def search_docker_tags(filters \\ %{}, limit \\ 100, offset \\ 0, sort \\ ["built_at"]) do
    filters
    |> docker_tag_search_query()
    |> docker_tag_order(sort)
    |> limit(^limit)
    |> offset(^offset)
    |> Repo.all()
  end

  def count_docker_tags(filters \\ %{}) do
    filters
    |> docker_tag_search_query()
    |> Repo.aggregate(:count, :id)
  end

  @doc """
  Returns a page of matching Docker tags together with the total match count.

  The page and the count are separate queries, so the total is kept coherent
  with the page if tags change between them, and the count is skipped entirely
  when the first page comes back empty.
  """
  def docker_tag_page(filters, limit, offset, sort \\ ["built_at"]) do
    results = search_docker_tags(filters, limit, offset, sort)

    total =
      if offset == 0 and results == [] do
        0
      else
        filters
        |> count_docker_tags()
        # The page and count are separate queries, so keep the pager coherent if
        # tags change between them.
        |> max(offset + length(results))
      end

    %{results: results, total: total}
  end

  def distinct_kinds(), do: distinct_values(Artifact, :kind)
  def distinct_arches(), do: distinct_values(Artifact, :arch)
  def distinct_oses(), do: distinct_values(Artifact, :os)
  def distinct_repos(), do: distinct_values(DockerTag, :repo)

  def docker_tag_filter_options() do
    %{
      repos: DockerTagSearch.repos(),
      arches: DockerTagSearch.arches(),
      oses: DockerTagSearch.oses()
    }
  end

  def distinct_docker_arches(), do: DockerTagSearch.arches()

  def distinct_docker_oses(), do: DockerTagSearch.oses()

  defp distinct_values(schema, field) do
    Repo.all(
      from(s in schema, distinct: true, select: field(s, ^field), order_by: field(s, ^field))
    )
  end

  defp artifact_search_query(filters) do
    query = blank_to_nil(Map.get(filters, :query))

    Artifact
    |> text_filter(query, [:name, :ref])
    |> eq_filter(:kind, Map.get(filters, :kind))
    |> eq_filter(:arch, Map.get(filters, :arch))
    |> eq_filter(:os, Map.get(filters, :os))
  end

  defp docker_tag_search_query(filters) do
    DockerTag
    |> eq_filter(:repo, Map.get(filters, :repo))
    |> prefix_filter(:tag, Map.get(filters, :tag))
    |> arch_prefix_filter(Map.get(filters, :arch))
    |> search_metadata_prefix_filter(:elixir_version, Map.get(filters, :elixir_version))
    |> search_metadata_prefix_filter(:erlang_version, Map.get(filters, :erlang_version))
    |> search_metadata_prefix_filter(:os, Map.get(filters, :os))
    |> search_metadata_prefix_filter(:os_version, Map.get(filters, :os_version))
  end

  defp docker_tag_order(query, sort) do
    query = Enum.reduce(sort, query, &docker_tag_order_field/2)
    query = if "built_at" in sort, do: query, else: docker_tag_order_field("built_at", query)
    order_by(query, [d], desc: d.id)
  end

  defp docker_tag_order_field("elixir_version", query) do
    order_by(query, [d],
      desc_nulls_last:
        fragment(
          "docker_tag_natural_sort_key(split_part(?->>'elixir_version', '-', 1))",
          d.search
        ),
      desc_nulls_last: fragment("strpos(?->>'elixir_version', '-') = 0", d.search),
      desc_nulls_last: fragment("docker_tag_natural_sort_key(?->>'elixir_version')", d.search)
    )
  end

  defp docker_tag_order_field("erlang_version", query) do
    order_by(query, [d],
      desc_nulls_last:
        fragment(
          "docker_tag_natural_sort_key(split_part(?->>'erlang_version', '-', 1))",
          d.search
        ),
      desc_nulls_last: fragment("strpos(?->>'erlang_version', '-') = 0", d.search),
      desc_nulls_last: fragment("docker_tag_natural_sort_key(?->>'erlang_version')", d.search)
    )
  end

  defp docker_tag_order_field("os", query) do
    order_by(query, [d], desc_nulls_last: fragment("?->>'os'", d.search))
  end

  defp docker_tag_order_field("os_version", query) do
    order_by(query, [d],
      desc_nulls_last: fragment("docker_tag_natural_sort_key(?->>'os_version')", d.search)
    )
  end

  defp docker_tag_order_field("built_at", query), do: order_by(query, [d], desc: d.built_at)
  defp docker_tag_order_field(_sort, query), do: query

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp dump_utc_datetime(%DateTime{} = datetime) do
    datetime
    |> DateTime.to_naive()
    |> NaiveDateTime.truncate(:microsecond)
  end

  defp dump_utc_datetime(%NaiveDateTime{} = datetime) do
    NaiveDateTime.truncate(datetime, :microsecond)
  end

  defp eq_filter(query, _field, nil), do: query
  defp eq_filter(query, _field, ""), do: query
  defp eq_filter(query, field, value), do: from(s in query, where: field(s, ^field) == ^value)

  defp prefix_filter(query, _field, nil), do: query
  defp prefix_filter(query, _field, ""), do: query

  defp prefix_filter(query, field, value) do
    pattern = prefix_pattern(value)
    from(s in query, where: fragment("? LIKE ? ESCAPE '\\'", field(s, ^field), ^pattern))
  end

  defp arch_prefix_filter(query, nil), do: query
  defp arch_prefix_filter(query, ""), do: query

  defp arch_prefix_filter(query, value) when value in ["amd64", "arm64"] do
    from(d in query, where: fragment("? @> ?", d.archs, ^[value]))
  end

  defp arch_prefix_filter(query, value) do
    pattern = prefix_pattern(value)

    from(d in query,
      where:
        fragment(
          "EXISTS (SELECT 1 FROM unnest(?) AS arch(value) WHERE value LIKE ? ESCAPE '\\')",
          d.archs,
          ^pattern
        )
    )
  end

  defp search_metadata_prefix_filter(query, _field, nil), do: query
  defp search_metadata_prefix_filter(query, _field, ""), do: query

  defp search_metadata_prefix_filter(query, :elixir_version, value) do
    pattern = prefix_pattern(value)

    from(d in query,
      where: fragment("?->>'elixir_version' LIKE ? ESCAPE '\\'", d.search, ^pattern)
    )
  end

  defp search_metadata_prefix_filter(query, :erlang_version, value) do
    pattern = prefix_pattern(value)

    from(d in query,
      where: fragment("?->>'erlang_version' LIKE ? ESCAPE '\\'", d.search, ^pattern)
    )
  end

  defp search_metadata_prefix_filter(query, :os, value) do
    pattern = prefix_pattern(value)
    from(d in query, where: fragment("?->>'os' LIKE ? ESCAPE '\\'", d.search, ^pattern))
  end

  defp search_metadata_prefix_filter(query, :os_version, value) do
    pattern = prefix_pattern(value)

    from(d in query,
      where: fragment("?->>'os_version' LIKE ? ESCAPE '\\'", d.search, ^pattern)
    )
  end

  defp prefix_pattern(value), do: escape_like(value) <> "%"

  defp text_filter(query, nil, _fields), do: query

  defp text_filter(query, text, [first_field | rest_fields]) do
    pattern = "%" <> escape_like(text) <> "%"

    conditions =
      Enum.reduce(rest_fields, dynamic([s], ilike(field(s, ^first_field), ^pattern)), fn field,
                                                                                         acc ->
        dynamic([s], ^acc or ilike(field(s, ^field), ^pattern))
      end)

    from(s in query, where: ^conditions)
  end

  defp escape_like(string) do
    String.replace(string, ~r/([\\%_])/, "\\\\\\1")
  end

  def docker_tags(repo) do
    Repo.all(
      from(d in DockerTag,
        where: d.repo == ^repo,
        select: {d.tag, d.archs}
      )
    )
  end

  @doc """
  The subset of `tags` that exist for `repo`, as a set.

  The checker probes its (small) expected tag set with this instead of loading
  a repo's full tag history; the lookup runs on the unique `(repo, tag)` index.
  """
  def docker_tags_present(_repo, []), do: MapSet.new()

  def docker_tags_present(repo, tags) do
    Repo.all(
      from(d in DockerTag,
        where: d.repo == ^repo and d.tag in ^tags,
        select: d.tag
      ),
      timeout: @long_query_timeout
    )
    |> MapSet.new()
  end

  @doc """
  The architectures a single tag covers, or `nil` if the tag is absent. Used to
  tell whether a manifest tag already spans every architecture.
  """
  def docker_tag_archs(repo, tag) do
    Repo.one(
      from(d in DockerTag,
        where: d.repo == ^repo and d.tag == ^tag,
        select: d.archs
      )
    )
  end

  @doc """
  `{repo, tag}` for every tag of `repos` whose search metadata carries one of
  `os_versions`. Scopes the checker's erlang reads to current base images —
  a fraction of the full history.
  """
  def erlang_tags_for_os_versions(repos, os_versions) do
    Repo.all(
      from(d in DockerTag,
        where:
          d.repo in ^repos and
            fragment("?->>'os_version' = ANY(?)", d.search, ^os_versions),
        select: {d.repo, d.tag}
      ),
      timeout: @long_query_timeout
    )
  end

  @doc """
  `{tag, archs}` for every per-arch tag whose manifest is missing or lacks one
  of the built archs. The whole diff runs in Postgres; only mismatches (normally
  none) reach the caller. Tags that exist only in the manifest repo are ignored,
  as is a manifest carrying more archs than were built.
  """
  def manifest_mismatches(manifest_repo, amd64_repo, arm64_repo) do
    # Tags are unique per repo, so the built-arch sets come from a full join of
    # two index-only scans on (repo, tag) — no sort or aggregate over the
    # repos' full histories, which also keeps the plan fast regardless of
    # work_mem (a GROUP BY formulation degrades ~4x once its sort fits in
    # memory). The ::text[] cast is required: archs is varchar[] and array
    # containment does not unify varchar[] with text[].
    %{rows: rows} =
      Repo.query!(
        """
        SELECT p.tag, p.archs
        FROM (
          SELECT COALESCE(a.tag, b.tag) AS tag,
                 CASE WHEN b.tag IS NULL THEN ARRAY['amd64']
                      WHEN a.tag IS NULL THEN ARRAY['arm64']
                      ELSE ARRAY['amd64', 'arm64'] END AS archs
          FROM (SELECT tag FROM docker_tags WHERE repo = $2) a
          FULL JOIN (SELECT tag FROM docker_tags WHERE repo = $3) b ON a.tag = b.tag
        ) AS p
        LEFT JOIN docker_tags m ON m.repo = $1 AND m.tag = p.tag
        WHERE m.id IS NULL OR NOT (m.archs::text[] @> p.archs)
        ORDER BY p.tag COLLATE "C"
        """,
        [manifest_repo, amd64_repo, arm64_repo],
        timeout: @long_query_timeout
      )

    Enum.map(rows, fn [tag, archs] -> {tag, archs} end)
  end

  # build_requests is small, so collecting the reserved tag names and matching
  # against the list is cheap.
  defp reserved_targets() do
    from(br in BuildRequest, where: br.state in ["pending", "completed"])
    |> Repo.all()
    |> Enum.flat_map(&BuildRequest.targets/1)
  end

  defp reserved(query), do: where(query, [d], d.tag in ^reserved_targets())

  defp unreserved(query), do: where(query, [d], d.tag not in ^reserved_targets())

  defp stale_per_arch(cutoff, current_os_versions) do
    from(d in DockerTag,
      where: d.repo in ^@docker_cleanup_per_arch_repos and d.built_at < ^cutoff
    )
    |> keep_current_erlang(current_os_versions)
  end

  # An empty list means the build matrix could not be read, which protects every
  # erlang tag. `<> ALL('{}')` is true, so leaving this to the general clause
  # would delete the lot.
  defp keep_current_erlang(query, []) do
    where(query, [d], d.repo not in ^@erlang_arch_repos)
  end

  # An erlang per-arch tag on one of the os_versions the build matrix currently
  # targets is kept whatever its age. DockerChecker.expected_elixir_tags/0 reads
  # those rows to decide which Elixir images to build and ranks them by version,
  # not by date, so the newest tag of an old OTP line stays in use indefinitely.
  # A tag whose metadata carries no os_version is kept, spelled out rather than
  # left to `NULL <> ALL(...)` returning NULL.
  defp keep_current_erlang(query, current_os_versions) do
    where(
      query,
      [d],
      d.repo not in ^@erlang_arch_repos or
        fragment(
          "?->>'os_version' IS NOT NULL AND ?->>'os_version' <> ALL(?)",
          d.search,
          d.search,
          ^current_os_versions
        )
    )
  end

  @doc "Per-repo count of the tags a run would delete."
  def count_stale_per_arch_tags(cutoff, current_os_versions) do
    stale_per_arch(cutoff, current_os_versions)
    |> unreserved()
    |> group_by([d], d.repo)
    |> select([d], {d.repo, count(d.id)})
    |> Repo.all(timeout: @long_query_timeout)
    |> Map.new()
  end

  @doc "Up to `limit` deletable `{repo, tag}` pairs."
  def stale_per_arch_tags(cutoff, limit, current_os_versions) do
    stale_per_arch(cutoff, current_os_versions)
    |> unreserved()
    |> limit(^limit)
    |> select([d], {d.repo, d.tag})
    |> Repo.all(timeout: @long_query_timeout)
  end

  @doc """
  The subset of `repo_tags` still deletable: present, older than `cutoff`,
  unreserved and not an erlang tag the build matrix still targets. Re-checked
  per chunk because a run is slow enough for a tag to get reserved or re-pushed
  while it works.
  """
  def deletable_docker_tags([], _cutoff, _current_os_versions), do: []

  def deletable_docker_tags(repo_tags, cutoff, current_os_versions) do
    {repos, tags} = Enum.unzip(repo_tags)
    wanted = MapSet.new(repo_tags)

    from(d in DockerTag,
      where: d.repo in ^Enum.uniq(repos) and d.tag in ^Enum.uniq(tags),
      where: d.built_at < ^cutoff,
      select: {d.repo, d.tag}
    )
    |> unreserved()
    |> keep_current_erlang(current_os_versions)
    |> Repo.all(timeout: @long_query_timeout)
    # The two `in` clauses match a cross product, so drop pairs not asked for.
    |> Enum.filter(&MapSet.member?(wanted, &1))
  end

  @doc """
  The ids of the given `DockerTag` rows that a build request reserves, as a
  MapSet. Lets the tags page flag reserved tags without re-deriving the match.
  """
  def reserved_docker_tag_ids([]), do: MapSet.new()

  def reserved_docker_tag_ids(tags) do
    ids = Enum.map(tags, & &1.id)

    from(d in DockerTag, where: d.id in ^ids, select: d.id)
    |> reserved()
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "Drops `docker_tags` rows for the given `{repo, tag}` pairs, after Docker Hub deletion."
  def delete_docker_tags([]), do: :ok

  def delete_docker_tags(repo_tags) do
    repo_tags
    |> Enum.group_by(fn {repo, _tag} -> repo end, fn {_repo, tag} -> tag end)
    |> Enum.each(fn {repo, tags} ->
      from(d in DockerTag, where: d.repo == ^repo and d.tag in ^tags)
      |> Repo.delete_all(timeout: @long_query_timeout)
    end)

    :ok
  end

  def base_image_tags(repo) do
    Repo.all(
      from(b in BaseImageTag,
        where: b.repo == ^repo,
        select: b.tag
      )
    )
  end

  def replace_base_image_tags(repo, tags) do
    now = DateTime.utc_now()
    tags = Enum.uniq(tags)
    rows = Enum.map(tags, &%{repo: repo, tag: &1, inserted_at: now, updated_at: now})

    # Prune vanished tags but keep existing rows untouched, so inserted_at marks
    # when a base image first appeared rather than the last reconcile.
    Repo.transaction(fn ->
      Repo.delete_all(from(b in BaseImageTag, where: b.repo == ^repo and b.tag not in ^tags))
      Repo.insert_all(BaseImageTag, rows, on_conflict: :nothing, conflict_target: [:repo, :tag])
    end)

    :ok
  end

  @doc "Maps each `{os, os_version}` base image to when Bob first saw it."
  def base_image_first_seen() do
    Repo.all(from(b in BaseImageTag, select: {b.repo, b.tag, b.inserted_at}))
    |> Enum.flat_map(fn
      {"library/" <> os, tag, inserted_at} -> [{{os, tag}, inserted_at}]
      _other -> []
    end)
    |> Map.new()
  end

  @doc """
  `{os, tag}` for every base image first seen on or after `cutoff`. A recent
  base image is one of the components that makes a build worth triggering.
  """
  def recent_base_image_versions(cutoff) do
    Repo.all(
      from(b in BaseImageTag,
        where: b.inserted_at >= ^cutoff,
        select: {b.repo, b.tag}
      )
    )
    |> Enum.flat_map(fn
      {"library/" <> os, tag} -> [{os, tag}]
      _other -> []
    end)
    |> MapSet.new()
  end

  def upsert(attrs) do
    %Artifact{}
    |> Artifact.changeset(attrs)
    |> Repo.insert!(
      on_conflict: {:replace, [:ref, :sha256, :built_at, :updated_at]},
      conflict_target: [:kind, :arch, :os, :name]
    )
  end

  @doc """
  Bulk-upserts artifact rows in a single statement, replacing
  `ref`/`sha256`/`built_at` on a conflicting `(kind, arch, os, name)`. The
  backfill imports each builds.txt with one insert rather than a query per line.
  Rows must already carry dumped values (e.g. `built_at` as a `DateTime`).
  """
  def import_artifacts([]), do: :ok

  def import_artifacts(rows) do
    now = DateTime.utc_now()

    rows =
      rows
      |> Enum.uniq_by(&{&1.kind, &1.arch, &1.os, &1.name})
      |> Enum.map(&Map.merge(&1, %{inserted_at: now, updated_at: now}))

    Repo.insert_all(Artifact, rows,
      on_conflict: {:replace, [:ref, :sha256, :built_at, :updated_at]},
      conflict_target: [:kind, :arch, :os, :name]
    )

    :ok
  end

  def built_otp_refs(arch, os) do
    Repo.all(
      from(a in Artifact,
        where: a.kind == "otp" and a.arch == ^arch and a.os == ^os,
        select: {a.name, a.ref}
      )
    )
    |> Map.new()
  end

  def builds_txt(arch, os) do
    Repo.all(
      from(a in Artifact,
        where: a.kind == "otp" and a.arch == ^arch and a.os == ^os,
        order_by: fragment("? COLLATE \"C\"", a.name),
        select: {a.name, a.ref, a.built_at, a.sha256}
      )
    )
    |> Enum.map_join(fn
      {name, ref, built_at, nil} ->
        "#{name} #{ref} #{format_date(built_at)}\n"

      {name, ref, built_at, sha256} ->
        "#{name} #{ref} #{format_date(built_at)} #{sha256}\n"
    end)
  end

  def generate_builds_txt(arch, os) do
    {:ok, path} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@builds_txt_lock, lock_key(arch, os)])

        path = "builds/otp/#{arch}/#{os}/builds.txt"
        content = builds_txt(arch, os)

        Bob.Store.put_file(path, content,
          cache_control: "public,max-age=3600",
          meta: [
            {"surrogate-key", surrogate_keys(arch, os)},
            {"surrogate-control", "public,max-age=604800"}
          ]
        )

        sign_key = Application.get_env(:bob, :builds_sign_key)

        case Bob.Store.sign_content(sign_key, content) do
          nil ->
            :ok

          signature ->
            signed_path = path <> ".signed"

            Bob.Store.put_file(signed_path, signature,
              cache_control: "public,max-age=3600",
              meta: [
                {"surrogate-key", surrogate_keys(arch, os)},
                {"surrogate-control", "public,max-age=604800"}
              ]
            )
        end

        path
      end)

    path
  end

  # The lock serializes concurrent regenerations of the same (arch, os) so the
  # last writer renders from the latest rows. It is a performance guard, not a
  # correctness guard: a hash collision between two (arch, os) pairs only makes
  # them serialize unnecessarily, since each render is scoped by arch/os anyway.
  defp lock_key(arch, os) do
    :erlang.phash2("#{arch}/#{os}", 2_147_483_647)
  end

  defp surrogate_keys(arch, os) do
    "builds builds/otp builds/otp/#{arch} builds/otp/#{arch}/#{os} builds/otp/#{arch}/#{os}/txt builds/otp/#{arch}/#{os}/txt-signed"
  end

  defp purge_keys(arch, os, name) do
    "builds/otp/#{arch}/#{os}/txt builds/otp/#{arch}/#{os}/txt-signed builds/otp/#{arch}/#{os}/#{name}"
  end

  defp format_date(built_at) do
    Calendar.strftime(built_at, "%Y-%m-%dT%H:%M:%SZ")
  end
end
