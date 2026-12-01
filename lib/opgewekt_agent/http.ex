defmodule OpgewektAgent.HTTP do
  @moduledoc """
  HTTP requests with Erlang's `:httpc`: full certificate checks against the
  system's CA certificates for https, plain http only where allowed (the
  Supervisor, a local platform). Bodies are binaries; headers are given and
  returned as `{String.t(), String.t()}` with lower case names.
  """

  @type response :: {:ok, pos_integer(), [{String.t(), String.t()}], binary()} | {:error, term()}

  @doc """
  Sends a request. `body` is `nil` (no body) or `{content_type, binary}`.
  Options: `:timeout` (ms, default 30 s).
  """
  @spec request(
          atom(),
          String.t(),
          [{String.t(), String.t()}],
          nil | {String.t(), iodata()},
          keyword()
        ) ::
          response()
  def request(method, url, headers, body \\ nil, opts \\ []) do
    headers = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    url = String.to_charlist(url)

    request =
      case body do
        nil -> {url, headers}
        {type, data} -> {url, headers, String.to_charlist(type), IO.iodata_to_binary(data)}
      end

    case :httpc.request(method, request, options(to_string(url), opts), body_format: :binary) do
      {:ok, {{_, status, _}, response_headers, response_body}} ->
        {:ok, status, Enum.map(response_headers, fn {k, v} -> {to_string(k), to_string(v)} end),
         response_body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Downloads `url` into the file `path`, streamed (for files too large for memory)."
  @spec download(String.t(), [{String.t(), String.t()}], Path.t(), keyword()) ::
          :ok | {:error, term()}
  def download(url, headers, path, opts \\ []) do
    headers = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    case :httpc.request(:get, {String.to_charlist(url), headers}, options(url, opts),
           stream: String.to_charlist(path)
         ) do
      {:ok, :saved_to_file} -> :ok
      {:ok, {{_, status, _}, _headers, _body}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "`:httpc` options for a URL."
  def options(url, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    base = [timeout: timeout, connect_timeout: 15_000]

    if String.starts_with?(url, "https://") do
      base ++
        [
          ssl: [
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            depth: 4,
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]
        ]
    else
      base
    end
  end
end
