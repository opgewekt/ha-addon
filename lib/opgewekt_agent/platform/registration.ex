defmodule OpgewektAgent.Platform.Registration do
  @moduledoc """
  First contact with the platform: `POST /api/boxes/register` with the
  installer company's provisioning secret. Returns the box id, its token
  (shown only this once) and a claim code.

  Uses Erlang's `:httpc` with full certificate checks against the system's
  CA certificates, so no HTTP library is needed for this one call. The
  secret and the token are never logged.
  """

  require Logger

  @type error ::
          :invalid_secret
          | :already_claimed
          | :other_installer
          | {:invalid, map()}
          | {:rate_limited, pos_integer()}
          | {:unavailable, term()}

  @doc """
  Registers the box. `platform_url` is the platform (`https://...`), `secret`
  the provisioning secret.
  """
  @spec register(String.t(), String.t(), String.t()) ::
          {:ok, %{required(String.t()) => String.t()}} | {:error, error()}
  def register(platform_url, secret, hardware_id) do
    url = String.to_charlist(platform_url <> "/api/boxes/register")
    body = JSON.encode!(%{hardware_id: hardware_id, agent_version: OpgewektAgent.version()})
    headers = [{~c"authorization", String.to_charlist("Bearer " <> secret)}]

    request = {url, headers, ~c"application/json", body}

    case :httpc.request(:post, request, http_options(platform_url), body_format: :binary) do
      {:ok, {{_, status, _}, response_headers, response_body}} ->
        result(status, response_headers, response_body)

      {:error, reason} ->
        {:error, {:unavailable, reason}}
    end
  end

  defp result(201, _headers, body) do
    case JSON.decode(body) do
      {:ok, %{"box_id" => _, "token" => _, "claim_code" => _} = credentials} ->
        {:ok, credentials}

      _ ->
        {:error, {:unavailable, :unexpected_response}}
    end
  end

  defp result(401, _headers, _body), do: {:error, :invalid_secret}

  defp result(409, _headers, body) do
    case JSON.decode(body) do
      {:ok, %{"error" => "other_installer"}} -> {:error, :other_installer}
      _ -> {:error, :already_claimed}
    end
  end

  defp result(422, _headers, body) do
    case JSON.decode(body) do
      {:ok, %{"errors" => errors}} -> {:error, {:invalid, errors}}
      _ -> {:error, {:invalid, %{}}}
    end
  end

  defp result(429, headers, _body) do
    retry_after =
      case List.keyfind(headers, ~c"retry-after", 0) do
        {_, value} -> value |> to_string() |> Integer.parse() |> elem(0)
        nil -> 3_600
      end

    {:error, {:rate_limited, max(retry_after, 1)}}
  end

  defp result(status, _headers, _body), do: {:error, {:unavailable, {:http_status, status}}}

  defp http_options("https://" <> _) do
    [
      timeout: 30_000,
      connect_timeout: 15_000,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  # Plain http is only allowed for localhost (see OpgewektAgent.Options)
  defp http_options(_url), do: [timeout: 30_000, connect_timeout: 15_000]
end
