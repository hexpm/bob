defmodule Bob.JobOutputTest do
  use ExUnit.Case, async: false

  import Bob.LogLines, only: [capture_log_lines: 1]

  alias Bob.JobOutput

  setup do
    dir = Path.join(System.tmp_dir!(), "bob-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "out.txt")

    on_exit(fn ->
      Application.delete_env(:bob, :job_output_bucket)
      Application.delete_env(:bob, :job_output_req_options)
      Application.delete_env(:bob, :agent_name)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, path: path}
  end

  defp output_lines(lines) do
    for {:warning, %{event: "job.output"} = fields} <- lines, do: fields
  end

  test "logs the last 64 KB of the output in 8 KB parts", %{dir: dir, path: path} do
    File.write!(path, String.duplicate("a", 10_000) <> String.duplicate("b", 65_536))

    lines =
      capture_log_lines(fn ->
        assert JobOutput.keep(path, {:script, "otp/otp.sh"}, ["master", "ubuntu-22.04"]) == nil
      end)

    parts = output_lines(lines)
    assert length(parts) == 8
    assert Enum.map(parts, & &1.part) == Enum.to_list(1..8)
    assert Enum.all?(parts, &(byte_size(&1.output) == 8_192))
    assert Enum.map_join(parts, & &1.output) == String.duplicate("b", 65_536)

    assert %{
             message: "Job output",
             action: ~s({:script, "otp/otp.sh"}),
             args: ~s(["master", "ubuntu-22.04"]),
             directory: ^dir,
             output_url: nil,
             parts: 8
           } = hd(parts)
  end

  test "logs output shorter than a part as one line", %{path: path} do
    File.write!(path, "make: *** [all] Error 2\n")

    assert [%{part: 1, parts: 1, output: "make: *** [all] Error 2\n"}] =
             output_lines(capture_log_lines(fn -> JobOutput.keep(path, {:cmd, "make"}, []) end))
  end

  test "replaces bytes that aren't UTF-8 in the logged output", %{path: path} do
    File.write!(path, <<"ok ", 0xFF, " done">>)

    assert [%{output: "ok � done"}] =
             output_lines(capture_log_lines(fn -> JobOutput.keep(path, {:cmd, "make"}, []) end))
  end

  test "uploads the whole output to the bucket and logs its URL", %{dir: dir, path: path} do
    test = self()
    output = String.duplicate("x", 100_000)
    File.write!(path, output)

    Application.put_env(:bob, :job_output_bucket, "bob-job-output")
    Application.put_env(:bob, :agent_name, "bob-agent-amd64-abcd1234")

    Application.put_env(:bob, :job_output_req_options,
      plug: {Req.Test, JobOutput},
      retry: false
    )

    Req.Test.stub(JobOutput, fn
      %Plug.Conn{host: "metadata.google.internal"} = conn ->
        send(test, {:metadata, Plug.Conn.get_req_header(conn, "metadata-flavor")})
        Req.Test.json(conn, %{"access_token" => "vm-token", "expires_in" => 3599})

      %Plug.Conn{host: "storage.googleapis.com"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
        conn = Plug.Conn.fetch_query_params(conn)

        send(
          test,
          {:upload, conn.request_path, conn.query_params,
           Plug.Conn.get_req_header(conn, "authorization"), body}
        )

        Req.Test.json(conn, %{"name" => conn.query_params["name"]})
    end)

    name = "#{Date.utc_today()}/bob-agent-amd64-abcd1234/#{Path.basename(dir)}.txt"
    url = "gs://bob-job-output/#{name}"

    lines = capture_log_lines(fn -> assert JobOutput.keep(path, {:cmd, "make"}, []) == url end)

    assert_received {:metadata, ["Google"]}

    assert_received {:upload, "/upload/storage/v1/b/bob-job-output/o",
                     %{"uploadType" => "media", "name" => ^name}, ["Bearer vm-token"], ^output}

    assert Enum.all?(output_lines(lines), &(&1.output_url == url))
  end

  test "logs the output without a URL when the upload fails", %{path: path} do
    File.write!(path, "error\n")

    Application.put_env(:bob, :job_output_bucket, "bob-job-output")
    Application.put_env(:bob, :agent_name, "bob-agent-amd64-abcd1234")

    Application.put_env(:bob, :job_output_req_options,
      plug: {Req.Test, JobOutput},
      retry: false
    )

    Req.Test.stub(JobOutput, fn
      %Plug.Conn{host: "metadata.google.internal"} = conn ->
        Req.Test.json(conn, %{"access_token" => "vm-token", "expires_in" => 3599})

      conn ->
        conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "forbidden"})
    end)

    lines = capture_log_lines(fn -> assert JobOutput.keep(path, {:cmd, "make"}, []) == nil end)

    assert [%{output: "error\n", output_url: nil}] = output_lines(lines)

    assert [{:warning, %{message: "Uploading job output to bob-job-output failed" <> _}}] =
             Enum.reject(lines, fn {_level, fields} -> fields[:event] == "job.output" end)
  end
end
