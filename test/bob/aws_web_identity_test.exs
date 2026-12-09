defmodule Bob.AwsWebIdentityTest do
  use ExUnit.Case, async: false

  alias Bob.AwsWebIdentity

  setup do
    path = Path.join(System.tmp_dir!(), "bob-aws-token-#{System.unique_integer([:positive])}")
    File.write!(path, "service-account-token\n")

    Application.put_env(:bob, :aws_web_identity, %{
      role: "arn:aws:iam::123456789012:role/bob-prod",
      token_path: path,
      req_options: [plug: {Req.Test, AwsWebIdentity}, retry: false]
    })

    :persistent_term.erase(AwsWebIdentity)

    on_exit(fn ->
      Application.delete_env(:bob, :aws_web_identity)
      :persistent_term.erase(AwsWebIdentity)
      File.rm(path)
    end)

    :ok
  end

  test "exchanges the service account token for the role's session credentials" do
    test = self()

    Req.Test.stub(AwsWebIdentity, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:sts, URI.decode_query(body)})
      Plug.Conn.send_resp(conn, 200, sts_response(expires_in: 3600))
    end)

    assert AwsWebIdentity.request_options() == [
             access_key_id: "ASIAEXAMPLE",
             secret_access_key: "secret",
             security_token: "session-token"
           ]

    assert_received {:sts,
                     %{
                       "Action" => "AssumeRoleWithWebIdentity",
                       "RoleArn" => "arn:aws:iam::123456789012:role/bob-prod",
                       "RoleSessionName" => "bob",
                       "WebIdentityToken" => "service-account-token"
                     }}
  end

  test "reuses the credentials until five minutes before they expire" do
    test = self()

    Req.Test.stub(AwsWebIdentity, fn conn ->
      send(test, :sts)
      Plug.Conn.send_resp(conn, 200, sts_response(expires_in: 3600))
    end)

    AwsWebIdentity.request_options()
    AwsWebIdentity.request_options()
    assert_received :sts
    refute_received :sts

    Req.Test.stub(AwsWebIdentity, fn conn ->
      send(test, :sts)
      Plug.Conn.send_resp(conn, 200, sts_response(expires_in: 299))
    end)

    :persistent_term.erase(AwsWebIdentity)
    AwsWebIdentity.request_options()
    AwsWebIdentity.request_options()
    assert_received :sts
    assert_received :sts
  end

  test "raises when STS rejects the token" do
    Req.Test.stub(AwsWebIdentity, &Plug.Conn.send_resp(&1, 403, "<ErrorResponse/>"))

    assert_raise RuntimeError, ~r/HTTP 403/, fn -> AwsWebIdentity.request_options() end
  end

  test "signs nothing itself without an :aws_web_identity config" do
    Application.delete_env(:bob, :aws_web_identity)
    assert AwsWebIdentity.request_options() == []
  end

  defp sts_response(expires_in: seconds) do
    expiration =
      DateTime.utc_now()
      |> DateTime.add(seconds)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    """
    <AssumeRoleWithWebIdentityResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
      <AssumeRoleWithWebIdentityResult>
        <Credentials>
          <AccessKeyId>ASIAEXAMPLE</AccessKeyId>
          <SecretAccessKey>secret</SecretAccessKey>
          <SessionToken>session-token</SessionToken>
          <Expiration>#{expiration}</Expiration>
        </Credentials>
      </AssumeRoleWithWebIdentityResult>
    </AssumeRoleWithWebIdentityResponse>
    """
  end
end
