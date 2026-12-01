defmodule OpgewektAgent.Backup do
  @moduledoc """
  Makes a Home Assistant backup for the platform (`backup_run` in the box
  protocol, see `docs/wiki/backups.md` in the platform repository):

  1. asks the Supervisor for a full backup, encrypted with the password
     the platform sent (the site's own) and without the recorder's
     database when asked;
  2. downloads it into the data directory;
  3. uploads it to the platform in parts of `part_bytes`, over HTTPS with
     the box token, resuming where the platform says it is after an error;
  4. completes it with the file's size and SHA-256;
  5. removes the file and the Supervisor's copy, also when it failed, so
     backups never fill the Pi.

  Runs in a task started by `OpgewektAgent.Platform.Link`; returns `:ok`
  or `{:error, reason}` with a short reason for the platform. The password
  and the token are never logged.
  """

  require Logger

  alias OpgewektAgent.HTTP

  # Attempts per part before giving up, with these pauses in between
  @retry_ms [1_000, 5_000, 15_000, 30_000, 60_000, 60_000, 120_000, 120_000]

  @doc """
  Makes and uploads the backup of `run`. Options: `:platform_url`,
  `:token`, `:data_dir`, `:ha_version`, and for tests `:supervisor` (an
  `OpgewektAgent.Backup.Supervisor`), `:request` (like
  `OpgewektAgent.HTTP.request/5`) and `:retry_ms`.
  """
  @spec run(map(), keyword()) :: :ok | {:error, String.t()}
  def run(%{"backup_id" => id, "password" => password} = run, opts) do
    supervisor = Keyword.get(opts, :supervisor, OpgewektAgent.Backup.SupervisorAPI)
    dir = Keyword.fetch!(opts, :data_dir)
    path = Path.join(dir, "backup-#{id}.tar")
    clean_old_files(dir)

    name = run["name"] || "Opgewekt"
    Logger.info("Making backup #{id}")

    case supervisor.create_full(name, password, run["exclude_database"] != false) do
      {:ok, slug} ->
        try do
          with :ok <- download(supervisor, slug, path),
               :ok <- check_size(path, run["max_bytes"]),
               :ok <- upload(path, run, opts),
               :ok <- complete(path, slug, run, opts) do
            Logger.info("Backup #{id} uploaded (#{div(File.stat!(path).size, 1024)} KB)")
            :ok
          end
        after
          File.rm(path)
          supervisor.delete(slug)
        end

      {:error, reason} ->
        Logger.warning("The Supervisor couldn't make backup #{id}: #{inspect(reason)}")
        {:error, "supervisor: " <> short(reason)}
    end
  end

  defp download(supervisor, slug, path) do
    case supervisor.download(slug, path) do
      :ok -> :ok
      {:error, reason} -> {:error, "download: " <> short(reason)}
    end
  end

  defp check_size(path, max) do
    case File.stat(path) do
      {:ok, %{size: 0}} -> {:error, "empty_backup"}
      {:ok, %{size: size}} when is_integer(max) and size > max -> {:error, "too_large"}
      {:ok, _stat} -> :ok
      {:error, reason} -> {:error, "download: " <> short(reason)}
    end
  end

  # Leftovers of a backup that was interrupted by a restart
  defp clean_old_files(dir) do
    for file <- Path.wildcard(Path.join(dir, "backup-*.tar")), do: File.rm(file)
  end

  ## Upload

  defp upload(path, run, opts) do
    total = File.stat!(path).size
    part = run["part_bytes"] || 4_194_304

    File.open(path, [:read, :binary, :raw], fn file ->
      with {:ok, offset} <- offset(run, opts),
           do: send_parts(file, offset, total, part, run, opts, 0)
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, "read: " <> short(reason)}
    end
  end

  defp send_parts(_file, offset, total, _part, _run, _opts, _failures) when offset >= total,
    do: :ok

  defp send_parts(file, offset, total, part, run, opts, failures) do
    {:ok, data} = :file.pread(file, offset, min(part, total - offset))
    last = offset + byte_size(data) - 1

    response =
      request(
        opts,
        :put,
        url(run, opts, "/content"),
        [
          {"content-range", "bytes #{offset}-#{last}/#{total}"}
        ],
        {"application/octet-stream", data}
      )

    case response do
      {:ok, 200, %{"offset" => next}} ->
        send_parts(file, next, total, part, run, opts, 0)

      # The platform has more or less than we thought (a lost answer)
      {:ok, 409, %{"offset" => actual}} ->
        send_parts(file, actual, total, part, run, opts, failures)

      {:ok, status, %{"error" => error}} when status in [404, 410, 413] ->
        {:error, "platform: " <> error}

      other ->
        retry(other, failures, opts, fn ->
          send_parts(file, offset, total, part, run, opts, failures + 1)
        end)
    end
  end

  defp offset(run, opts, failures \\ 0) do
    case request(opts, :get, url(run, opts, ""), []) do
      {:ok, 200, %{"offset" => offset}} ->
        {:ok, offset}

      {:ok, status, %{"error" => error}} when status in [404, 410] ->
        {:error, "platform: " <> error}

      other ->
        retry(other, failures, opts, fn -> offset(run, opts, failures + 1) end)
    end
  end

  defp complete(path, slug, run, opts, failures \\ 0) do
    body =
      JSON.encode!(%{
        size: File.stat!(path).size,
        sha256: sha256(path),
        slug: slug,
        ha_version: opts[:ha_version]
      })

    case request(opts, :post, url(run, opts, "/complete"), [], {"application/json", body}) do
      {:ok, 200, _body} ->
        :ok

      {:ok, status, %{"error" => error}} when status in [404, 410, 422] ->
        {:error, "platform: " <> error}

      other ->
        retry(other, failures, opts, fn -> complete(path, slug, run, opts, failures + 1) end)
    end
  end

  defp retry(response, failures, opts, again) do
    delays = Keyword.get(opts, :retry_ms, @retry_ms)

    case Enum.at(delays, failures) do
      nil ->
        {:error, "upload: " <> short(response)}

      delay ->
        Logger.info("Backup upload: #{short(response)}; retrying in #{div(delay, 1000)} s")
        Process.sleep(delay)
        again.()
    end
  end

  defp request(opts, method, url, headers, body \\ nil) do
    request = Keyword.get(opts, :request, &HTTP.request/5)
    headers = [{"authorization", "Bearer " <> Keyword.fetch!(opts, :token)} | headers]

    case request.(method, url, headers, body, timeout: 120_000) do
      {:ok, status, _headers, response} ->
        case JSON.decode(response) do
          {:ok, decoded} when is_map(decoded) -> {:ok, status, decoded}
          _ -> {:ok, status, %{}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp url(%{"backup_id" => id}, opts, suffix),
    do:
      String.trim_trailing(Keyword.fetch!(opts, :platform_url), "/") <>
        "/api/boxes/backups/#{id}" <> suffix

  defp sha256(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp short({:ok, status, %{"error" => error}}), do: "#{status} #{error}"
  defp short({:ok, status, _body}), do: "HTTP #{status}"
  defp short({:error, reason}), do: short(reason)
  defp short({:supervisor, status, message}), do: "#{status} #{message}" |> String.slice(0, 150)
  defp short(reason) when is_binary(reason), do: String.slice(reason, 0, 150)
  defp short(reason), do: reason |> inspect() |> String.slice(0, 150)
end
