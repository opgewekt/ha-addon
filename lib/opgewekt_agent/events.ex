defmodule OpgewektAgent.Events do
  @moduledoc """
  Events the agent records for the installation's activity log
  (`agent_started`, `entity_unavailable`, `ha_unavailable`, ...), kept in
  the store (`:events`) until the platform answered, so they survive
  outages and restarts. Each has its own `event_id`; the platform stores an
  event once, so resending is safe.

  At most 1,000 are kept; the oldest go first. Recording an event tells the
  platform link, which sends at most 100 per message.
  """
  use GenServer

  require Logger

  alias OpgewektAgent.Store

  @max_kept 1_000

  @doc """
  Options: `:store`, `:notify` (the process told about new events, default
  the platform link), `:started` (record `agent_started`, default true) and
  `:name`.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Records an event. `severity` is `info`, `warning` or `error`."
  @spec record(GenServer.server(), String.t(), map(), String.t()) :: :ok
  def record(server \\ __MODULE__, kind, payload \\ %{}, severity \\ "info") do
    GenServer.cast(server, {:record, kind, payload, severity, DateTime.utc_now()})
  end

  @doc "The oldest unsent events, at most `max`."
  @spec checkout(GenServer.server(), pos_integer()) :: [map()]
  def checkout(server \\ __MODULE__, max \\ 100), do: GenServer.call(server, {:checkout, max})

  @doc "The platform answered for these events. Returns whether more are waiting."
  @spec ack(GenServer.server(), [String.t()]) :: boolean()
  def ack(server \\ __MODULE__, event_ids), do: GenServer.call(server, {:ack, event_ids})

  @doc "Forgets all events (the box was released)."
  def clear(server \\ __MODULE__), do: GenServer.call(server, :clear)

  @doc "The number of unsent events."
  def count(server \\ __MODULE__), do: GenServer.call(server, :count)

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, Store)
    events = Store.get(store, :events) || []

    state = %{
      store: store,
      events: events,
      notify: Keyword.get(opts, :notify, OpgewektAgent.Platform.Link)
    }

    if Keyword.get(opts, :started, true) do
      GenServer.cast(
        self(),
        {:record, "agent_started", %{"version" => OpgewektAgent.version()}, "info",
         DateTime.utc_now()}
      )
    end

    {:ok, state}
  end

  @impl true
  def handle_cast({:record, kind, payload, severity, at}, state) do
    event = %{
      "event_id" => OpgewektAgent.UUID.generate(),
      "kind" => kind,
      "severity" => severity,
      "payload" => payload,
      "occurred_at" => at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    Logger.info("Event #{kind} #{if payload == %{}, do: "", else: inspect(payload)}")
    state = save(state, Enum.take(state.events ++ [event], -@max_kept))
    notify(state.notify)
    {:noreply, state}
  end

  @impl true
  def handle_call({:checkout, max}, _from, state),
    do: {:reply, Enum.take(state.events, max), state}

  def handle_call({:ack, ids}, _from, state) do
    ids = MapSet.new(ids)
    state = save(state, Enum.reject(state.events, &(&1["event_id"] in ids)))
    {:reply, state.events != [], state}
  end

  def handle_call(:clear, _from, state), do: {:reply, :ok, save(state, [])}
  def handle_call(:count, _from, state), do: {:reply, length(state.events), state}

  defp save(state, events) do
    case Store.put(state.store, :events, if(events == [], do: nil, else: events)) do
      :ok -> :ok
      {:error, reason} -> Logger.error("Can't store events: #{inspect(reason)}")
    end

    %{state | events: events}
  end

  defp notify(nil), do: :ok

  defp notify(target) do
    case GenServer.whereis(target) do
      nil -> :ok
      pid -> send(pid, {:outbox_ready, "events"})
    end
  end
end
