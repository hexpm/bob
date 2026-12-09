defmodule Bob.JobOutput do
  @moduledoc """
  Keeps the output of a script that failed. The output file lives in the job's
  directory on the agent, which an autoscaled agent's VM takes with it when it
  retires.

  The last 64 KB go to the log as `job.output` lines. With a
  `:job_output_bucket` the whole file is also uploaded to that Cloud Storage
  bucket with the access token of the VM's service account.
  """

  require Logger

  @tail_bytes 65_536

  # Docker splits a log line longer than 16 KB into separate log entries, so
  # each line carries at most 8 KB of output, which leaves room for the JSON
  # escaping and the other fields.
  @part_bytes 8_192

  @token_url "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"
  @upload_url "https://storage.googleapis.com/upload/storage/v1/b"

  @doc """
  Uploads and logs the output file `path` of `action` run with `args`.

  Returns the `gs://` URL of the uploaded file, or `nil` without a bucket or
  when the upload failed.
  """
  def keep(path, action, args) do
    url = upload(path)
    log_tail(path, action, args, url)
    url
  end

  defp log_tail(path, action, args, url) do
    parts = path |> tail() |> chunk()
    count = length(parts)

    parts
    |> Enum.with_index(1)
    |> Enum.each(fn {part, index} ->
      Logger.warning(%{
        message: "Job output",
        event: "job.output",
        action: inspect(action),
        args: inspect(args),
        directory: Path.dirname(path),
        output_url: url,
        part: index,
        parts: count,
        output: String.replace_invalid(part)
      })
    end)
  end

  defp tail(path) do
    %File.Stat{size: size} = File.stat!(path)
    offset = max(size - @tail_bytes, 0)

    File.open!(path, [:read, :binary], fn file ->
      case :file.pread(file, offset, size - offset) do
        {:ok, data} -> data
        :eof -> ""
      end
    end)
  end

  defp chunk(<<part::binary-size(@part_bytes), rest::binary>>), do: [part | chunk(rest)]
  defp chunk(""), do: []
  defp chunk(part), do: [part]

  defp upload(path) do
    case Application.get_env(:bob, :job_output_bucket) do
      nil ->
        nil

      bucket ->
        name = object_name(path)

        case put_object(bucket, name, File.read!(path)) do
          :ok ->
            "gs://#{bucket}/#{name}"

          {:error, reason} ->
            Logger.warning("Uploading job output to #{bucket} failed: #{inspect(reason)}")
            nil
        end
    end
  end

  defp object_name(path) do
    agent = Application.fetch_env!(:bob, :agent_name)
    directory = path |> Path.dirname() |> Path.basename()
    "#{Date.utc_today()}/#{agent}/#{directory}.txt"
  end

  defp put_object(bucket, name, body) do
    options = Application.get_env(:bob, :job_output_req_options, [])

    with {:ok, token} <- token(options) do
      result =
        Req.post(
          "#{@upload_url}/#{bucket}/o",
          [
            params: [uploadType: "media", name: name],
            headers: [{"authorization", "Bearer #{token}"}, {"content-type", "text/plain"}],
            body: body,
            retry: :transient,
            receive_timeout: 30_000
          ] ++ options
        )

      case result do
        {:ok, %Req.Response{status: 200}} -> :ok
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp token(options) do
    result =
      Req.get(
        @token_url,
        [headers: [{"metadata-flavor", "Google"}], retry: :transient] ++ options
      )

    case result do
      {:ok, %Req.Response{status: 200, body: %{"access_token" => token}}} -> {:ok, token}
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {:metadata, status, body}}
      {:error, reason} -> {:error, {:metadata, reason}}
    end
  end
end
