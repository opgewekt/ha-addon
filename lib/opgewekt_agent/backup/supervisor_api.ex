defmodule OpgewektAgent.Backup.SupervisorAPI do
  @moduledoc """
  The part of Home Assistant's Supervisor API that backups need
  (`hassio_api: true` and `hassio_role: backup` in `addon/config.yaml`):
  make a full backup, download it and delete it again. The Supervisor
  token comes from the add-on's environment (`config/runtime.exs`).
  """

  alias OpgewektAgent.HTTP

  @behaviour OpgewektAgent.Backup.Supervisor

  # A full backup of a large installation can take a while
  @create_timeout_ms 60 * 60 * 1_000

  @impl true
  def create_full(name, password, exclude_database?) do
    body =
      JSON.encode!(%{
        name: name,
        password: password,
        compressed: true,
        homeassistant_exclude_database: exclude_database?
      })

    with {:ok, config} <- config(),
         {:ok, 200, _headers, response} <-
           HTTP.request(
             :post,
             config[:url] <> "/backups/new/full",
             auth(config),
             {"application/json", body},
             timeout: @create_timeout_ms
           ),
         {:ok, %{"result" => "ok", "data" => %{"slug" => slug}}} <- JSON.decode(response) do
      {:ok, slug}
    else
      {:ok, status, _headers, response} -> {:error, {:supervisor, status, message(response)}}
      {:ok, other} -> {:error, {:supervisor, message(other)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def download(slug, path) do
    with {:ok, config} <- config() do
      HTTP.download(config[:url] <> "/backups/#{slug}/download", auth(config), path,
        timeout: @create_timeout_ms
      )
    end
  end

  @impl true
  def delete(slug) do
    with {:ok, config} <- config(),
         {:ok, 200, _headers, _body} <-
           HTTP.request(:delete, config[:url] <> "/backups/#{slug}", auth(config)) do
      :ok
    else
      {:ok, status, _headers, _body} -> {:error, {:supervisor, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp config do
    case Application.get_env(:opgewekt_agent, :supervisor_api) do
      [url: _, token: _] = config -> {:ok, config}
      _ -> {:error, :no_supervisor}
    end
  end

  defp auth(config), do: [{"authorization", "Bearer " <> config[:token]}]

  defp message(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, %{"message" => message}} -> message
      _ -> String.slice(body, 0, 200)
    end
  end

  defp message(%{"message" => message}), do: message
  defp message(other), do: inspect(other) |> String.slice(0, 200)
end
