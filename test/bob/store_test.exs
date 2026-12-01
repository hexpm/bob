defmodule Bob.StoreTest do
  use ExUnit.Case

  alias Bob.Store

  setup do
    Bob.FakeHttpClient.reset()
    :ok
  end

  describe "fetch_text/1" do
    test "returns the body for an existing object" do
      Bob.FakeHttpClient.reset()

      Bob.FakeHttpClient.stub(
        :get,
        "https://s3.amazonaws.com/s3.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt",
        200,
        "OTP-27.0 abc 2026-01-02T03:04:05Z deadbeef\n"
      )

      assert Bob.Store.fetch_text("builds/otp/amd64/ubuntu-24.04/builds.txt") ==
               "OTP-27.0 abc 2026-01-02T03:04:05Z deadbeef\n"
    end

    test "returns nil when the object does not exist" do
      Bob.FakeHttpClient.reset()
      assert Bob.Store.fetch_text("builds/otp/amd64/ubuntu-24.04/builds.txt") == nil
    end
  end

  describe "with an AWS web identity role" do
    setup do
      path = Path.join(System.tmp_dir!(), "bob-aws-token-#{System.unique_integer([:positive])}")
      File.write!(path, "service-account-token")

      Application.put_env(:bob, :aws_web_identity, %{
        role: "arn:aws:iam::123456789012:role/bob-prod",
        token_path: path,
        req_options: [plug: {Req.Test, Bob.AwsWebIdentity}, retry: false]
      })

      :persistent_term.erase(Bob.AwsWebIdentity)

      on_exit(fn ->
        Application.delete_env(:bob, :aws_web_identity)
        :persistent_term.erase(Bob.AwsWebIdentity)
        File.rm(path)
      end)

      expiration = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

      Req.Test.stub(Bob.AwsWebIdentity, fn conn ->
        Plug.Conn.send_resp(conn, 200, """
        <AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials>
        <AccessKeyId>ASIAEXAMPLE</AccessKeyId><SecretAccessKey>secret</SecretAccessKey>
        <SessionToken>session-token</SessionToken><Expiration>#{expiration}</Expiration>
        </Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>
        """)
      end)

      :ok
    end

    test "signs S3 requests with the role's session credentials" do
      url = "https://s3.amazonaws.com/s3.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt"
      Bob.FakeHttpClient.stub(:get, url, 200, "OTP-27.0\n")

      assert Store.fetch_text("builds/otp/amd64/ubuntu-24.04/builds.txt") == "OTP-27.0\n"
      assert_received {Bob.FakeHttpClient, :get, ^url, headers}
      assert {"X-Amz-Security-Token", "session-token"} in headers

      assert Enum.any?(headers, fn {name, value} ->
               name == "Authorization" and String.contains?(value, "Credential=ASIAEXAMPLE/")
             end)
    end
  end

  describe "put_file/3" do
    test "uploads the body to the bucket path" do
      Bob.FakeHttpClient.stub(
        :put,
        "https://s3.amazonaws.com/s3.hex.pm/builds/otp/amd64/ubuntu-24.04/builds.txt",
        200,
        ""
      )

      assert %{status_code: 200} =
               Store.put_file(
                 "builds/otp/amd64/ubuntu-24.04/builds.txt",
                 "OTP-27.0 abc 2026-01-01T00:00:00Z hash\n",
                 cache_control: "public,max-age=3600",
                 meta: [
                   {"surrogate-key", "builds"},
                   {"surrogate-control", "public,max-age=604800"}
                 ]
               )
    end
  end
end
