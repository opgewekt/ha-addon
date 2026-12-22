defmodule OpgewektAgent.Store do
  @moduledoc """
  The agent's persistent state, in `<data dir>/state/<key>.json`: one JSON
  file per key (credentials, applied config, current plan, ...).

  Writes are atomic: the value goes to a temporary file that is synced and
  then renamed over the old one, so a power cut leaves either the old or
  the new value, never half a file. Values are kept in memory too, so
  reads don't touch the SD card.

  Keys are atoms from `keys/0`; values anything that encodes as JSON (maps
  come back with string keys).
  """
  use GenServer

  require Logger

  @keys [
    :identity,
    :name,
    :credentials,
    :claim,
    :config,
    :plan,
    :events,
    :tests,
    :restore,
    :test_restore
  ]

  @doc "The keys the store knows."
  def keys, do: @keys

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Reads a value, or nil."
  @spec get(GenServer.server(), atom()) :: term()
  def get(server \\ __MODULE__, key) when key in @keys, do: GenServer.call(server, {:get, key})

  @doc "Writes a value to disk and memory. `nil` deletes it."
  @spec put(GenServer.server(), atom(), term()) :: :ok | {:error, term()}
  def put(server \\ __MODULE__, key, value) when key in @keys,
    do: GenServer.call(server, {:put, key, value})

  @impl true
  def init(opts) do
    dir = Path.join(Keyword.get_lazy(opts, :data_dir, &OpgewektAgent.data_dir/0), "state")
    File.mkdir_p!(dir)
    {:ok, %{dir: dir, values: Map.new(@keys, &{&1, read(dir, &1)})}}
  end

  @impl true
  def handle_call({:get, key}, _from, state), do: {:reply, state.values[key], state}

  def handle_call({:put, key, value}, _from, state) do
    case write(state.dir, key, value) do
      :ok -> {:reply, :ok, put_in(state.values[key], decode_like_disk(value))}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp path(dir, key), do: Path.join(dir, "#{key}.json")

  defp read(dir, key) do
    case File.read(path(dir, key)) do
      {:ok, json} ->
        case JSON.decode(json) do
          {:ok, value} ->
            value

          {:error, _} ->
            Logger.error("Ignoring unreadable state file #{key}.json")
            nil
        end

      {:error, :enoent} ->
        nil
    end
  end

  defp write(dir, key, nil) do
    case File.rm(path(dir, key)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      error -> error
    end
  end

  defp write(dir, key, value) do
    tmp = path(dir, key) <> ".tmp"

    with {:ok, json} <- encode(value),
         :ok <- write_synced(tmp, json) do
      File.rename(tmp, path(dir, key))
    end
  end

  defp encode(value) do
    {:ok, JSON.encode!(value)}
  rescue
    error -> {:error, error}
  end

  defp write_synced(path, data) do
    File.open(path, [:write, :binary], fn file ->
      :ok = IO.binwrite(file, data)
      :ok = :file.sync(file)
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # What a value looks like after a restart, so reads never depend on
  # whether the value was just written or loaded from disk
  defp decode_like_disk(nil), do: nil
  defp decode_like_disk(value), do: value |> JSON.encode!() |> JSON.decode!()
end
