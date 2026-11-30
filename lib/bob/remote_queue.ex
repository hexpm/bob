defmodule Bob.RemoteQueue do
  require Logger

  # Jobs call these to queue follow-up work, so a failed request raises and
  # fails the job.
  def add(module, args) do
    {:ok, nil} = request("/api/queue/add", %{module: module, args: args})
  end

  def docker_add(repo, tag, archs) do
    {:ok, nil} = request("/api/docker/add", %{repo: repo, tag: tag, archs: archs})
  end

  def success({:local, id}) do
    Bob.Queue.success(id)
  end

  def success({:remote, id}) do
    done_request(:success, id)
  end

  def failure({:local, id}) do
    Bob.Queue.failure(id)
  end

  def failure({:remote, id}) do
    done_request(:failure, id)
  end

  def requeue({:local, id}) do
    Bob.Queue.requeue(id)
  end

  def requeue({:remote, id}) do
    done_request(:requeue, id)
  end

  def local_queue(max_weight, weights) do
    Application.get_env(:bob, :local_jobs)
    |> prioritize()
    |> start_jobs(max_weight, weights)
    |> Enum.map(fn {id, module, args} -> {{:local, id}, module, args} end)
  end

  @doc """
  Claims remote jobs from the master. Returns `:error` when the master didn't
  answer.
  """
  def remote_queue(max_weight, weights) do
    case start_request(Application.get_env(:bob, :remote_jobs), max_weight, weights) do
      {:ok, jobs} ->
        {:ok, Enum.map(jobs, fn {id, module, args} -> {{:remote, id}, module, args} end)}

      :error ->
        :error
    end
  end

  @doc """
  Asks the master whether this agent, idle since the unix time `idle_since`,
  may retire. Returns `{:ok, retire?}`, or `:error` when the master didn't
  answer.
  """
  def retire(idle_since) do
    body = %{
      agent: Application.get_env(:bob, :agent_name),
      arch: Application.get_env(:bob, :agent_arch),
      idle_since: idle_since,
      git_sha: System.get_env("GIT_SHA", "unknown")
    }

    case request("/api/agents/retire", body) do
      {:ok, %{retire: retire?}} when is_boolean(retire?) -> {:ok, retire?}
      _other -> :error
    end
  end

  def prioritize(jobs) do
    jobs
    |> Enum.group_by(&apply_job(&1, :priority, []), & &1)
    |> Enum.sort_by(fn {priority, _jobs} -> priority end)
    |> Enum.flat_map(fn {_priority, jobs} -> Enum.shuffle(jobs) end)
  end

  # Don't do lower priority jobs if there is still higher priority jobs in queue.
  # This would ensure lower priority jobs with lower weight cannot race ahead
  # higher priority jobs with higher weight.
  def start_jobs(modules, max_weight, weights, agent \\ nil) do
    {started_jobs, _weights} =
      Enum.flat_map_reduce(Stream.cycle(modules ++ [:end]), {weights, false}, fn
        :end, {weights, true} ->
          {[], {weights, false}}

        :end, {weights, false} ->
          {:halt, weights}

        module, {weights, started?} ->
          concurrency_key = apply_job(module, :concurrency, [])

          new_weight = Map.get(weights, concurrency_key, 0) + apply_job(module, :weight, [])

          if new_weight <= max_weight do
            case Bob.Queue.start(module, agent) do
              {:ok, {id, args}} ->
                weights = Map.put(weights, concurrency_key, new_weight)
                {[{id, module, args}], {weights, true}}

              :error ->
                {[], {weights, started?}}
            end
          else
            {[], {weights, started?}}
          end
      end)

    started_jobs
  end

  defp apply_job({module, _key}, fun, args), do: apply(module, fun, args)
  defp apply_job(module, fun, args), do: apply(module, fun, args)

  # A report the master doesn't take is logged by request/2. The row stays
  # running on the master until its queue maintenance requeues it.
  defp done_request(type, id) do
    request("/api/queue/#{type}", %{id: id})
    :ok
  end

  defp start_request([], _max_weight, _weights) do
    {:ok, []}
  end

  defp start_request(remote_jobs, max_weight, weights) do
    body = %{
      jobs: remote_jobs,
      max_weight: max_weight,
      weights: weights,
      agent: Application.get_env(:bob, :agent_name)
    }

    case request("/api/queue/start", body) do
      {:ok, %{jobs: jobs}} -> {:ok, jobs}
      _other -> :error
    end
  end

  defp request(url, body) do
    url = Application.get_env(:bob, :master_url) <> url
    secret = Application.get_env(:bob, :agent_secret)

    headers = [{"authorization", secret}, {"content-type", "application/vnd.bob+erlang"}]
    body = Bob.Plug.ErlangFormat.encode_to_iodata!(body)

    result =
      Bob.HTTP.track_request(:post, url, fn ->
        Bob.HTTP.retry("BobMaster", fn -> Bob.HTTP.request(:post, url, headers, body) end)
      end)

    case decode_response(result) do
      {:ok, body} ->
        {:ok, body}

      {:error, reason} ->
        Logger.error(%{
          message: "Bob master request failed",
          event: "master.request_failed",
          url: url,
          reason: inspect(reason)
        })

        {:error, reason}
    end
  end

  defp decode_response({:ok, 200, _headers, body}), do: Bob.Plug.ErlangFormat.decode(body)
  defp decode_response({:ok, 204, _headers, ""}), do: {:ok, nil}
  defp decode_response({:ok, status, _headers, _body}), do: {:error, {:status, status}}
  defp decode_response({:error, reason}), do: {:error, reason}
end
