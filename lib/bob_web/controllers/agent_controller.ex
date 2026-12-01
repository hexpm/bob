defmodule BobWeb.AgentController do
  use BobWeb, :controller

  def retire(conn, params) do
    retire? =
      Bob.Autoscaler.retire(params.agent, params.arch, params.idle_since, params.git_sha)

    conn
    |> put_resp_header("content-type", "application/vnd.bob+erlang")
    |> send_resp(200, Bob.Plug.ErlangFormat.encode_to_iodata!(%{retire: retire?}))
  end
end
