defmodule OpgewektAgent.Telemetry do
  @moduledoc """
  Samples the mapped read entities of the active devices
  (`OpgewektAgent.Telemetry.Sources`) every 10 seconds and keeps them in
  the disk buffer (`OpgewektAgent.Telemetry.Buffer`). Every minute the
  journal is sealed and the platform link is told; the link sends one batch
  at a time (`checkout/1`, `ack/2`).

  While Home Assistant is unreachable nothing is sampled: its last states
  would be stale. It also records events:

    * `entity_unavailable` (warning) when a mapped entity has had no value
      for 60 s, once per outage, and `entity_available` when it is back
    * `ha_unavailable` (warning) when Home Assistant has been unreachable
      for 60 s, and `ha_available` when it is back
  """
  use GenServer

  require Logger

  alias OpgewektAgent.{Events, Status, Store}
  alias OpgewektAgent.Telemetry.{Buffer, Sources}

  @tick_ms 10_000
  @report_after_s 60
  @max_batch 5_000

  @doc """
  Options, mostly for tests: `:data_dir`, `:store`, `:events`, `:status`,
  `:notify` (told when a batch is ready, default the platform link),
  `:state_fun` and `:available_fun` (Home Assistant), `:auto` (tick on the
  clock, default true), `:buffer` (options for `Buffer.open/2`) and `:name`.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Takes the samples of the slot at `now` (what the clock does every 10 s)."
  def tick(server \\ __MODULE__, now), do: GenServer.call(server, {:tick, now})

  @doc """
  The batch to send (`%{\"batch_id\", \"samples\"}`), the same one until it
  is acknowledged, or `:empty`.
  """
  def checkout(server \\ __MODULE__), do: GenServer.call(server, :checkout)

  @doc "The platform answered the batch. Returns whether more is waiting."
  def ack(server \\ __MODULE__, batch_id), do: GenServer.call(server, {:ack, batch_id})

  @doc "Deletes the buffer (the box was released)."
  def clear(server \\ __MODULE__), do: GenServer.call(server, :clear)

  @doc "Samples waiting to be sent."
  def count(server \\ __MODULE__), do: GenServer.call(server, :count)

  ## Server

  @impl true
  def init(opts) do
    data_dir = Keyword.get_lazy(opts, :data_dir, &OpgewektAgent.data_dir/0)

    state = %{
      buffer: Buffer.open(Path.join(data_dir, "telemetry"), Keyword.get(opts, :buffer, [])),
      store: Keyword.get(opts, :store, Store),
      events: Keyword.get(opts, :events, Events),
      status: Keyword.get(opts, :status, Status),
      notify: Keyword.get(opts, :notify, OpgewektAgent.Platform.Link),
      state_fun: Keyword.get(opts, :state_fun, &OpgewektAgent.HA.state/1),
      available_fun: Keyword.get(opts, :available_fun, &OpgewektAgent.HA.available?/0),
      # {asset_id, metric} => unix seconds when its value went missing
      missing_since: %{},
      # {asset_id, metric} reported as unavailable
      reported: MapSet.new(),
      ha_down_since: nil,
      ha_reported?: false
    }

    if Keyword.get(opts, :auto, true), do: schedule_tick()
    update_status(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    schedule_tick()
    {:noreply, do_tick(state, DateTime.utc_now())}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:tick, now}, _from, state), do: {:reply, :ok, do_tick(state, now)}

  def handle_call(:checkout, _from, state) do
    case Buffer.checkout(state.buffer, @max_batch) do
      {:ok, batch, buffer} -> {:reply, {:ok, batch}, %{state | buffer: buffer}}
      :empty -> {:reply, :empty, state}
    end
  end

  def handle_call({:ack, batch_id}, _from, state) do
    state = %{state | buffer: Buffer.ack(state.buffer, batch_id)}
    status(state, %{telemetry_sent_at: DateTime.utc_now() |> DateTime.truncate(:second)})
    update_status(state)
    {:reply, Buffer.sendable?(state.buffer), state}
  end

  def handle_call(:clear, _from, state) do
    state = %{state | buffer: Buffer.clear(state.buffer)}
    update_status(state)
    {:reply, :ok, state}
  end

  def handle_call(:count, _from, state), do: {:reply, Buffer.count(state.buffer), state}

  # Aligned to the next 10-second boundary of the clock
  defp schedule_tick do
    ms = System.os_time(:millisecond)
    Process.send_after(self(), :tick, @tick_ms - rem(ms, @tick_ms))
  end

  ## Sampling

  defp do_tick(state, now) do
    slot = Sources.slot(now)

    state =
      if state.available_fun.() do
        state |> ha_up() |> sample(slot)
      else
        ha_down(state, slot)
      end

    if Sources.minute?(slot), do: seal(state, now), else: state
  end

  defp sample(state, slot) do
    sources = state.store |> Store.get(:config) |> Sources.from_config() |> Sources.due(slot)
    {samples, seen} = Sources.read(sources, slot, state.state_fun)

    %{state | buffer: Buffer.append(state.buffer, samples)}
    |> track_entities(seen, slot)
  end

  defp seal(state, now) do
    {buffer, dropped} = Buffer.seal(state.buffer, now)
    if dropped > 0, do: Logger.warning("Telemetry buffer full: dropped #{dropped} old samples")
    state = %{state | buffer: buffer}
    update_status(state)
    if Buffer.sendable?(buffer), do: notify(state.notify)
    state
  end

  ## Availability

  defp track_entities(state, seen, slot) do
    Enum.reduce(seen, state, fn
      {source, :ok}, state ->
        key = {source.asset_id, source.metric}

        if key in state.reported do
          record(state, "entity_available", entity_payload(source), "info")
        end

        %{
          state
          | missing_since: Map.delete(state.missing_since, key),
            reported: MapSet.delete(state.reported, key)
        }

      {source, :missing}, state ->
        key = {source.asset_id, source.metric}
        since = Map.get(state.missing_since, key, slot)
        state = %{state | missing_since: Map.put(state.missing_since, key, since)}

        if slot - since >= @report_after_s and key not in state.reported do
          record(state, "entity_unavailable", entity_payload(source), "warning")
          %{state | reported: MapSet.put(state.reported, key)}
        else
          state
        end
    end)
  end

  defp entity_payload(source) do
    %{
      "asset_id" => source.asset_id,
      "asset" => source.asset,
      "role" => source.metric,
      "entity_id" => source.entity_id
    }
  end

  defp ha_up(%{ha_down_since: nil} = state), do: state

  defp ha_up(state) do
    if state.ha_reported?, do: record(state, "ha_available", %{}, "info")
    %{state | ha_down_since: nil, ha_reported?: false}
  end

  # Entity outages during a Home Assistant outage aren't the entities' own
  defp ha_down(state, slot) do
    since = state.ha_down_since || slot
    state = %{state | ha_down_since: since, missing_since: %{}}

    if slot - since >= @report_after_s and not state.ha_reported? do
      record(state, "ha_unavailable", %{}, "warning")
      %{state | ha_reported?: true}
    else
      state
    end
  end

  defp record(%{events: nil}, _kind, _payload, _severity), do: :ok

  defp record(state, kind, payload, severity) do
    if GenServer.whereis(state.events), do: Events.record(state.events, kind, payload, severity)
    :ok
  end

  ## Status

  defp update_status(state), do: status(state, %{telemetry_waiting: Buffer.count(state.buffer)})

  defp status(%{status: nil}, _changes), do: :ok

  defp status(state, changes) do
    if GenServer.whereis(state.status), do: Status.update(state.status, changes)
    :ok
  end

  defp notify(nil), do: :ok

  defp notify(target) do
    case GenServer.whereis(target) do
      nil -> :ok
      pid -> send(pid, {:outbox_ready, "telemetry"})
    end
  end
end
