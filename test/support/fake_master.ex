defmodule Bob.FakeMaster do
  @moduledoc """
  Serves the master's agent API on a loopback port for the calling test and
  points `:master_url` and `:agent_secret` at it. Each request with the agent
  secret is sent to the test process as `{:master, path, decoded_body}` and
  answered with the response stubbed for its path. Unless stubbed,
  `/api/queue/start` answers `%{jobs: []}`, `/api/agents/retire` answers
  `%{retire: false}` and anything else 404. A path stubbed with `:hang` gets no
  response until the test process exits. Requests without the secret get a 401.
  """

  import ExUnit.Callbacks

  @secret "fake-master-secret"

  def start() do
    test = self()
    responses = start_supervised!({Agent, fn -> %{} end}, id: {__MODULE__, :responses})

    plug = fn conn, _opts ->
      if Plug.Conn.get_req_header(conn, "authorization") == [@secret] do
        respond(conn, test, responses)
      else
        Plug.Conn.send_resp(conn, 401, "")
      end
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false},
        id: {__MODULE__, :server}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    put_env(:master_url, "http://127.0.0.1:#{port}")
    put_env(:agent_secret, @secret)

    responses
  end

  @doc """
  Answers requests to `path` with `status` and, for a 200, `body` encoded in
  the agent API's Erlang term format. With `:hang` as `status`, requests to
  `path` get no response until the test process exits.
  """
  def stub(responses, path, status, body \\ "")

  def stub(responses, path, :hang, _body) do
    Agent.update(responses, &Map.put(&1, path, :hang))
  end

  def stub(responses, path, status, body) do
    Agent.update(responses, &Map.put(&1, path, {status, body}))
  end

  defp respond(conn, test, responses) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {:ok, term} = Bob.Plug.ErlangFormat.decode(body)
    send(test, {:master, conn.request_path, term})

    case Agent.get(responses, &Map.get(&1, conn.request_path, default(conn.request_path))) do
      # Answering when the test process exits keeps the server's shutdown from
      # waiting on this connection.
      :hang ->
        ref = Process.monitor(test)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> Plug.Conn.send_resp(conn, 503, "")
        end

      {200, body} ->
        Plug.Conn.send_resp(conn, 200, Bob.Plug.ErlangFormat.encode_to_iodata!(body))

      {status, body} ->
        Plug.Conn.send_resp(conn, status, body)
    end
  end

  defp default("/api/queue/start"), do: {200, %{jobs: []}}
  defp default("/api/agents/retire"), do: {200, %{retire: false}}
  defp default(_path), do: {404, ""}

  defp put_env(key, value) do
    previous = Application.get_env(:bob, key)
    Application.put_env(:bob, key, value)
    on_exit(fn -> Application.put_env(:bob, key, previous) end)
  end
end
