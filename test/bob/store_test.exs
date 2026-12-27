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

  describe "sign_content/2" do
    test "returns nil when no key path is configured" do
      assert Store.sign_content(nil, "some content") == nil
    end

    test "returns a base64 signature for a valid PEM key" do
      pem_path = generate_test_key()

      signature = Store.sign_content(pem_path, "OTP-27.0 abc123 2026-01-01T00:00:00Z hash\n")

      assert is_binary(signature)
      assert {:ok, _} = Base.decode64(signature)
      assert byte_size(Base.decode64!(signature)) > 0
    end

    test "the signature verifies against the content using the matching public key" do
      pem_path = generate_test_key()
      pub_path = pem_path <> ".pub"

      {pub_pem, 0} = System.cmd("openssl", ["rsa", "-pubout", "-in", pem_path])
      File.write!(pub_path, pub_pem)

      content = "OTP-27.0 abc123 2026-01-01T00:00:00Z hash\n"
      content_path = pem_path <> ".content"
      File.write!(content_path, content)

      b64_sig = Store.sign_content(pem_path, content)
      sig_bytes = Base.decode64!(b64_sig)

      [pub_entry] = :public_key.pem_decode(pub_pem)
      public_key = :public_key.pem_entry_decode(pub_entry)
      assert :public_key.verify(content, :sha512, sig_bytes, public_key)
      refute :public_key.verify(content <> "x", :sha512, sig_bytes, public_key)

      {openssl_sig, 0} =
        System.cmd("openssl", ["dgst", "-sha512", "-sign", pem_path, content_path])

      assert sig_bytes == openssl_sig

      sig_path = pem_path <> ".sig"
      File.write!(sig_path, sig_bytes)

      {_output, exit_code} =
        System.cmd(
          "openssl",
          ["dgst", "-sha512", "-verify", pub_path, "-signature", sig_path, content_path]
        )

      assert exit_code == 0
    end
  end

  # Generates a 2048-bit RSA key into a temp file and returns its path.
  # The key is created once per process lifetime; the file persists across tests
  # within the test run (harmless temp file, cleaned up by the OS).
  defp generate_test_key() do
    pem_path = Path.join(System.tmp_dir!(), "bob_test_key.pem")

    unless File.exists?(pem_path) do
      {_out, 0} = System.cmd("openssl", ["genrsa", "-out", pem_path, "2048"])
    end

    pem_path
  end
end
