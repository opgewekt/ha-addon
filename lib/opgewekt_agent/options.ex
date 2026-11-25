defmodule OpgewektAgent.Options do
  @moduledoc """
  The add-on options the installer sets in Home Assistant, read from
  `options.json` in the data directory (Home Assistant writes it there).

    * `provisioning_secret` - the installer company's secret for registering
      the box. Never logged: it is left out of `inspect/1`.
    * `platform_url` - the platform, default `https://app.opgewekt.ai`.
      Must be `https`, except for `localhost` during development.
  """

  @derive {Inspect, except: [:provisioning_secret]}
  defstruct [:provisioning_secret, platform_url: "https://app.opgewekt.ai"]

  @type t :: %__MODULE__{provisioning_secret: String.t() | nil, platform_url: String.t()}

  @doc """
  Reads and validates the options from `dir`. A missing file gives the
  defaults (the add-on not configured yet).
  """
  @spec load(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def load(dir \\ OpgewektAgent.data_dir()) do
    case File.read(Path.join(dir, "options.json")) do
      {:ok, json} ->
        with {:ok, map} when is_map(map) <- decode(json) do
          parse(map)
        end

      {:error, :enoent} ->
        {:ok, %__MODULE__{}}

      {:error, reason} ->
        {:error, "can't read options.json: #{:file.format_error(reason)}"}
    end
  end

  defp decode(json) do
    case JSON.decode(json) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, "options.json is not a JSON object"}
    end
  end

  @doc "Validates an options map with string keys."
  @spec parse(map()) :: {:ok, t()} | {:error, String.t()}
  def parse(map) when is_map(map) do
    secret = blank_to_nil(map["provisioning_secret"])
    url = blank_to_nil(map["platform_url"]) || %__MODULE__{}.platform_url

    with {:ok, url} <- validate_url(url) do
      {:ok, %__MODULE__{provisioning_secret: secret, platform_url: url}}
    end
  end

  @doc "Whether the installer entered a provisioning secret."
  def configured?(%__MODULE__{provisioning_secret: secret}), do: is_binary(secret)

  defp validate_url(url) when is_binary(url) do
    url = String.trim_trailing(url, "/")

    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        {:ok, url}

      %URI{scheme: "http", host: host} when host in ["localhost", "127.0.0.1"] ->
        {:ok, url}

      _ ->
        {:error, "platform_url must be an https URL"}
    end
  end

  defp validate_url(_url), do: {:error, "platform_url must be an https URL"}

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil
end
