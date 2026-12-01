defmodule Bob.AwsWebIdentity do
  @moduledoc """
  Session credentials for the AWS role in the `:aws_web_identity` config,
  from STS AssumeRoleWithWebIdentity with the Kubernetes service account token
  the kubelet keeps in `token_path`. They're cached until five minutes before
  they expire.
  """

  import SweetXml, only: [sigil_x: 2]

  @endpoint "https://sts.us-east-1.amazonaws.com/"
  @refresh_before_seconds 300

  @doc """
  The ExAws request options that sign a request with the role's credentials,
  or `[]` without an `:aws_web_identity` config, where ExAws's own config
  supplies the credentials.
  """
  def request_options() do
    case Application.get_env(:bob, :aws_web_identity) do
      nil -> []
      config -> credentials(config)
    end
  end

  defp credentials(config) do
    now = System.system_time(:second)

    case :persistent_term.get(__MODULE__, nil) do
      %{expires_at: expires_at, options: options}
      when expires_at - @refresh_before_seconds > now ->
        options

      _ ->
        %{options: options} = cached = fetch!(config)
        :persistent_term.put(__MODULE__, cached)
        options
    end
  end

  defp fetch!(config) do
    token = config.token_path |> File.read!() |> String.trim()

    response =
      Req.post!(
        @endpoint,
        [
          form: [
            Action: "AssumeRoleWithWebIdentity",
            Version: "2011-06-15",
            RoleArn: config.role,
            RoleSessionName: "bob",
            WebIdentityToken: token
          ],
          retry: :transient,
          receive_timeout: 5_000
        ] ++ Map.get(config, :req_options, [])
      )

    if response.status != 200 do
      raise "STS AssumeRoleWithWebIdentity returned HTTP #{response.status}"
    end

    credentials =
      response.body
      |> SweetXml.parse(dtd: :none, quiet: true)
      |> SweetXml.xpath(
        ~x"/AssumeRoleWithWebIdentityResponse/AssumeRoleWithWebIdentityResult/Credentials"o,
        access_key_id: ~x"./AccessKeyId/text()"s,
        secret_access_key: ~x"./SecretAccessKey/text()"s,
        security_token: ~x"./SessionToken/text()"s,
        expiration: ~x"./Expiration/text()"s
      )

    with %{
           access_key_id: id,
           secret_access_key: key,
           security_token: token,
           expiration: expiration
         }
         when id != "" and key != "" and token != "" <- credentials,
         {:ok, expires_at, 0} <- DateTime.from_iso8601(expiration) do
      %{
        expires_at: DateTime.to_unix(expires_at),
        options: [access_key_id: id, secret_access_key: key, security_token: token]
      }
    else
      _ -> raise "STS AssumeRoleWithWebIdentity returned no credentials"
    end
  end
end
