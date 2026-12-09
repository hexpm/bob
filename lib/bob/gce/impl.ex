defmodule Bob.GCE.Impl do
  @moduledoc """
  Compute Engine REST client. Authenticates with the access token of the
  pod's Google service account from the GKE metadata server (Workload
  Identity).
  """

  @behaviour Bob.GCE

  @project "hexpm-prod"
  @base_url "https://compute.googleapis.com/compute/v1/projects/#{@project}"
  @token_url "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"

  @stockout_codes ["ZONE_RESOURCE_POOL_EXHAUSTED", "ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS"]
  @quota_codes ["QUOTA_EXCEEDED", "quotaExceeded"]

  # zoneOperations.wait returns after at most 2 minutes, done or not.
  @wait_timeout 150_000
  @max_waits 5

  @impl true
  def list_instances() do
    list_instances(nil, [])
  end

  defp list_instances(page_token, acc) do
    query =
      URI.encode_query(
        Enum.reject([filter: "labels.bob-agent:*", pageToken: page_token], fn {_key, value} ->
          is_nil(value)
        end)
      )

    with {:ok, body} <- get("#{@base_url}/aggregated/instances?#{query}"),
         {:ok, instances, next_page_token} <- parse_list_page(body) do
      case next_page_token do
        nil -> {:ok, acc ++ instances}
        token -> list_instances(token, acc ++ instances)
      end
    end
  end

  @doc false
  # A list missing a zone would show that zone's agents as gone, so a page
  # that names unreachable zones, in `unreachables` or as a scope with an
  # UNREACHABLE warning, fails the whole list. An empty zone's scope carries
  # a NO_RESULTS_ON_PAGE warning instead.
  def parse_list_page(body) do
    items = Map.get(body, "items", %{})

    unreachable =
      Map.get(body, "unreachables", []) ++
        for {scope, %{"warning" => %{"code" => "UNREACHABLE"}}} <- items, do: scope

    case unreachable do
      [] ->
        instances =
          items
          |> Map.values()
          |> Enum.flat_map(&Map.get(&1, "instances", []))
          |> Enum.map(&parse_instance/1)

        {:ok, instances, body["nextPageToken"]}

      unreachable ->
        {:error, {:unreachable, unreachable}}
    end
  end

  @doc false
  def parse_instance(instance) do
    # Compute Engine sends milliseconds and the zone's offset; the agents
    # table stores UTC with microsecond precision.
    created_at =
      case DateTime.from_iso8601(instance["creationTimestamp"] || "") do
        {:ok, %DateTime{microsecond: {microsecond, _precision}} = datetime, _offset} ->
          %{datetime | microsecond: {microsecond, 6}}

        {:error, _reason} ->
          nil
      end

    %{
      name: instance["name"],
      zone: last_segment(instance["zone"]),
      status: instance["status"],
      machine_type: last_segment(instance["machineType"]),
      provisioning_model: get_in(instance, ["scheduling", "provisioningModel"]) || "STANDARD",
      arch: get_in(instance, ["labels", "bob-agent"]),
      created_at: created_at
    }
  end

  defp last_segment(url), do: url |> String.split("/") |> List.last()

  @impl true
  def get_instance_template(region, name) do
    with {:ok, body} <- get("#{@base_url}/regions/#{region}/instanceTemplates/#{name}") do
      {:ok, Map.fetch!(body, "properties")}
    end
  end

  @impl true
  def create_instance(zone, template, body) do
    region = Bob.Autoscaler.Decision.region(zone)
    template = "projects/#{@project}/regions/#{region}/instanceTemplates/#{template}"

    url =
      "#{@base_url}/zones/#{zone}/instances?" <>
        URI.encode_query(sourceInstanceTemplate: template)

    # Not retried: a retry after a lost response would create a second
    # instance or fail on the name the first one took.
    result =
      with {:ok, token} <- token() do
        Bob.HTTP.track_request(:post, url, fn ->
          Bob.HTTP.request(:post, url, headers(token), JSON.encode!(body))
        end)
      end

    # Compute Engine refuses an insert with a 4xx before creating anything.
    # After a 5xx or a transport error the instance may exist.
    case result do
      {:ok, 200, _headers, response} ->
        wait_operation(zone, JSON.decode!(response), 0)

      {:ok, status, _headers, response} when status in 400..499 ->
        {:error, classify(response, {:rejected, {:http, status, response}})}

      {:ok, status, _headers, response} ->
        {:error, {:http, status, response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp wait_operation(_zone, %{"status" => "DONE"} = operation, _waits) do
    case operation do
      %{"error" => %{"errors" => errors}} ->
        codes = Enum.map(errors, & &1["code"])

        cond do
          Enum.any?(codes, &(&1 in @stockout_codes)) -> {:error, :stockout}
          Enum.any?(codes, &(&1 in @quota_codes)) -> {:error, :quota}
          true -> {:error, {:rejected, {:operation, errors}}}
        end

      _done ->
        :ok
    end
  end

  defp wait_operation(_zone, operation, @max_waits) do
    {:error, {:timeout, operation["name"]}}
  end

  defp wait_operation(zone, operation, waits) do
    url = "#{@base_url}/zones/#{zone}/operations/#{operation["name"]}/wait"

    with {:ok, operation} <- post(url, "", recv_timeout: @wait_timeout) do
      wait_operation(zone, operation, waits + 1)
    end
  end

  @impl true
  def delete_instance(zone, name) do
    url = "#{@base_url}/zones/#{zone}/instances/#{name}"

    case request(:delete, url, "", []) do
      {:ok, status, _headers, _body} when status in 200..299 -> :ok
      {:ok, 404, _headers, _body} -> :ok
      {:ok, status, _headers, body} -> {:error, {:http, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Error responses carry the codes in their JSON, either as an operation
  # error code or as a Google API error reason.
  defp classify(response, default) do
    cond do
      String.contains?(response, @stockout_codes) -> :stockout
      String.contains?(response, @quota_codes) -> :quota
      true -> default
    end
  end

  defp get(url) do
    case request(:get, url, "", []) do
      {:ok, 200, _headers, body} -> {:ok, JSON.decode!(body)}
      {:ok, status, _headers, body} -> {:error, {:http, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp post(url, body, opts) do
    case request(:post, url, body, opts) do
      {:ok, 200, _headers, body} -> {:ok, JSON.decode!(body)}
      {:ok, status, _headers, body} -> {:error, {:http, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request(method, url, body, opts) do
    with {:ok, token} <- token() do
      Bob.HTTP.track_request(method, url, fn ->
        Bob.HTTP.retry("GCE", fn ->
          Bob.HTTP.request(method, url, headers(token), body, opts)
        end)
      end)
    end
  end

  defp headers(token) do
    [{"authorization", "Bearer " <> token}, {"content-type", "application/json"}]
  end

  defp token() do
    result =
      Bob.HTTP.retry("GCEMetadata", fn ->
        Bob.HTTP.request(:get, @token_url, [{"metadata-flavor", "Google"}], "")
      end)

    case result do
      {:ok, 200, _headers, body} -> {:ok, Map.fetch!(JSON.decode!(body), "access_token")}
      {:ok, status, _headers, body} -> {:error, {:metadata, status, body}}
      {:error, reason} -> {:error, {:metadata, reason}}
    end
  end
end
