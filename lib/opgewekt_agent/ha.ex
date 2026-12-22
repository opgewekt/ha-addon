defmodule OpgewektAgent.HA do
  @moduledoc """
  The connection to Home Assistant's websocket API: entity states, kept up
  to date through `state_changed` events, and the entity and device
  registries for the inventory.

  In the add-on it connects to `ws://supervisor/core/websocket` with the
  Supervisor token; in development to `HA_URL` with `HA_TOKEN` (see
  `config/runtime.exs`). It reconnects with backoff when Home Assistant
  restarts, and sends a ping every 30 s.

  States are kept in an ETS table, so readers (telemetry, control) don't
  wait for this process. `state/1`, `inventory/0` and `updates/0` are the
  public API. When the first full set of states has arrived, and whenever
  the inventory or the updates change, `OpgewektAgent.Platform.Link` is
  told.

  Updates (`OpgewektAgent.HA.Updates`) follow the `update.*` entities as
  they change, but are only reported once they have been quiet for
  `:updates_settle_ms` (15 s): while Home Assistant starts, entities appear
  one by one, and a report made halfway would look like removed add-ons.
  The entity registry is read again (debounced) when it changes, so a new
  add-on gets its integration. The inventory is rebuilt (debounced) when an
  entity appears or disappears, also without access to the registries.

  Home Assistant rejects a command whose id isn't higher than every id
  before it on the connection: the fixed ids below go out in increasing
  order right after authenticating, later commands take `next_id`.
  """
  use GenServer

  require Logger

  alias OpgewektAgent.HA.{BatteryReports, Inventory, Updates}
  alias OpgewektAgent.Status

  @table __MODULE__.States
  @backoff_ms [1_000, 2_000, 5_000, 10_000, 30_000]
  @ping_ms 30_000
  @updates_settle_ms 15_000
  @registry_refresh_ms 5_000
  @inventory_refresh_ms 2_000

  # Command ids for the replies we wait for, sent in this order
  @get_states 1
  @subscribe 2
  @subscribe_registry 3
  @entity_registry 4
  @device_registry 5

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The current state of an entity (`%{\"state\" => ..., \"attributes\" => ...}`), or nil."
  @spec state(String.t()) :: map() | nil
  def state(entity_id) do
    case :ets.lookup(@table, entity_id) do
      [{^entity_id, state}] -> state
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Whether Home Assistant is connected and its states are current: false
  before the first full set of states arrived and while reconnecting (the
  states kept meanwhile are stale).
  """
  @spec available?() :: boolean()
  def available?, do: :persistent_term.get({__MODULE__, :available}, false)

  defp set_available(value) do
    if available?() != value, do: :persistent_term.put({__MODULE__, :available}, value)
  end

  @doc "The inventory (`%{hash:, entities:}`), or nil before the first states arrived."
  @spec inventory() :: map() | nil
  def inventory do
    GenServer.call(__MODULE__, :inventory)
  catch
    :exit, _ -> nil
  end

  @doc """
  The update entities (`%{hash:, updates:}`), or nil until they have settled
  after Home Assistant's states arrived.
  """
  @spec updates() :: map() | nil
  def updates do
    GenServer.call(__MODULE__, :updates)
  catch
    :exit, _ -> nil
  end

  @doc """
  Calls a Home Assistant service and waits for its result (at most 30 s):
  `:ok`, or `{:error, reason}` when Home Assistant isn't connected, the
  service failed (`{:service, code, message}`) or no answer came.
  """
  @spec call_service(String.t(), String.t(), map(), map()) :: :ok | {:error, term()}
  def call_service(domain, service, target \\ %{}, data \\ %{}) do
    GenServer.call(__MODULE__, {:call_service, domain, service, target, data}, 35_000)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc """
  Runs a script or presses a button: a battery mode (brief 13.5). A script
  is called as its own service, so the call waits until it has finished
  and reports its errors. `variables` go to a script as its fields (for
  example the grid target of the charge mode); a button ignores them.
  """
  @spec activate(String.t(), map()) :: :ok | {:error, term()}
  def activate(entity_id, variables \\ %{})

  def activate("script." <> object_id, variables),
    do: call_service("script", object_id, %{}, variables)

  def activate("button." <> _ = entity_id, _variables),
    do: call_service("button", "press", %{"entity_id" => entity_id})

  def activate("input_button." <> _ = entity_id, _variables),
    do: call_service("input_button", "press", %{"entity_id" => entity_id})

  def activate(entity_id, _variables), do: {:error, {:not_activatable, entity_id}}

  @doc "Sets a `number` or `input_number` entity."
  @spec set_number(String.t(), number()) :: :ok | {:error, term()}
  def set_number(entity_id, value) do
    domain = entity_id |> String.split(".", parts: 2) |> hd()

    if domain in ["number", "input_number"],
      do: call_service(domain, "set_value", %{"entity_id" => entity_id}, %{"value" => value}),
      else: {:error, {:not_a_number, entity_id}}
  end

  @doc "Turns a switch-like entity on or off."
  @spec switch(String.t(), boolean()) :: :ok | {:error, term()}
  def switch(entity_id, on?) do
    domain = entity_id |> String.split(".", parts: 2) |> hd()
    call_service(domain, if(on?, do: "turn_on", else: "turn_off"), %{"entity_id" => entity_id})
  end

  @doc """
  Sends a websocket command (`%{"type" => ...}` and its fields) and waits
  for its result (at most 30 s): `{:ok, result}`, or `{:error, reason}`
  like `call_service/4`.
  """
  @spec command(map()) :: {:ok, term()} | {:error, term()}
  def command(%{"type" => _} = command) do
    GenServer.call(__MODULE__, {:command, command}, 35_000)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Live battery reports for commissioning, or an empty map on any failure."
  def battery_reports(entities) do
    BatteryReports.read(entities, fn command ->
      GenServer.call(__MODULE__, {:battery_reports, command}, 1_500)
    end)
  catch
    :exit, _ -> %{}
  end

  @doc "The Home Assistant version, or nil."
  def version do
    GenServer.call(__MODULE__, :version)
  catch
    :exit, _ -> nil
  end

  ## Server

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])

    config =
      Keyword.get_lazy(opts, :config, fn ->
        Application.get_env(:opgewekt_agent, :home_assistant)
      end)

    state = %{
      config: config,
      conn: nil,
      websocket: nil,
      ref: nil,
      status: nil,
      resp_headers: [],
      # Frames that came with the upgrade response, before the websocket was
      # set up
      early_data: "",
      next_id: 10,
      attempt: 0,
      synced?: false,
      version: nil,
      entity_registry: %{},
      device_registry: %{},
      inventory: nil,
      # Updates as they are now, and as last settled (reported)
      updates: nil,
      settled_updates: nil,
      updates_timer: nil,
      updates_settle_ms: Keyword.get(opts, :updates_settle_ms, @updates_settle_ms),
      registry_timer: nil,
      # The id of the last entity registry refresh
      registry_request: nil,
      inventory_timer: nil,
      # Service calls and commands waiting for their result: id => {from, timer, kind}
      calls: %{}
    }

    if config do
      send(self(), :connect)
    else
      Logger.info("No Home Assistant connection configured")
      Status.update(%{home_assistant: :not_configured})
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:inventory, _from, state), do: {:reply, state.inventory, state}
  def handle_call(:updates, _from, state), do: {:reply, state.settled_updates, state}
  def handle_call(:version, _from, state), do: {:reply, state.version, state}

  def handle_call(
        {:call_service, _domain, _service, _target, _data},
        _from,
        %{synced?: false} = state
      ),
      do: {:reply, {:error, :unavailable}, state}

  def handle_call(
        {:call_service, _domain, _service, _target, _data},
        _from,
        %{websocket: nil} = state
      ),
      do: {:reply, {:error, :unavailable}, state}

  def handle_call({:call_service, domain, service, target, data}, from, state) do
    command =
      %{"type" => "call_service", "domain" => domain, "service" => service}
      |> then(&if(target == %{}, do: &1, else: Map.put(&1, "target", target)))
      |> then(&if(data == %{}, do: &1, else: Map.put(&1, "service_data", data)))

    {:noreply, start_call(state, from, :service, command)}
  end

  def handle_call({:battery_reports, command}, from, state) do
    if state.synced? and not is_nil(state.websocket) do
      {:noreply, start_call(state, from, :battery_reports, command)}
    else
      {:reply, {:error, :unavailable}, state}
    end
  end

  def handle_call({:command, _command}, _from, %{synced?: false} = state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call({:command, _command}, _from, %{websocket: nil} = state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call({:command, command}, from, state),
    do: {:noreply, start_call(state, from, :command, Map.delete(command, "id"))}

  @impl true
  def handle_info(:connect, state) do
    case connect(state) do
      {:ok, state} ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Can't connect to Home Assistant: #{inspect(reason)}")
        {:noreply, retry(state)}
    end
  end

  def handle_info({:call_timeout, id}, state) do
    case Map.pop(state.calls, id) do
      {{from, _timer, kind}, calls} ->
        GenServer.reply(from, {:error, :timeout})
        state = %{state | calls: calls}
        {:noreply, if(kind == :battery_reports, do: unsubscribe(state, id), else: state)}

      {nil, _calls} ->
        {:noreply, state}
    end
  end

  # The update entities were quiet long enough: report them if they changed
  def handle_info(:updates_settled, state) do
    state = %{state | updates_timer: nil}

    if state.updates &&
         state.updates.hash != (state.settled_updates && state.settled_updates.hash) do
      notify(:updates_changed)
      {:noreply, %{state | settled_updates: state.updates}}
    else
      {:noreply, state}
    end
  end

  def handle_info(:refresh_registry, state) do
    state = %{state | registry_timer: nil, registry_request: state.next_id}
    {:noreply, send_command(state, %{"type" => "config/entity_registry/list"})}
  end

  def handle_info(:refresh_inventory, state),
    do: {:noreply, refresh_inventory(%{state | inventory_timer: nil})}

  def handle_info(:ping, %{websocket: nil} = state), do: {:noreply, state}

  def handle_info(:ping, state) do
    Process.send_after(self(), :ping, @ping_ms)
    {:noreply, send_command(state, %{"type" => "ping"})}
  end

  def handle_info(message, %{conn: conn} = state) when conn != nil do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        {:noreply, Enum.reduce(responses, %{state | conn: conn}, &handle_response/2)}

      {:error, conn, reason, _responses} ->
        Logger.warning("Home Assistant connection lost: #{inspect(reason)}")
        {:noreply, retry(%{state | conn: conn})}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Connecting

  defp connect(%{config: config} = state) do
    uri = URI.parse(config[:url])
    {http_scheme, ws_scheme} = if uri.scheme == "wss", do: {:https, :wss}, else: {:http, :ws}

    with {:ok, conn} <- Mint.HTTP.connect(http_scheme, uri.host, uri.port, protocols: [:http1]),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(ws_scheme, conn, uri.path || "/", []) do
      {:ok,
       %{
         state
         | conn: conn,
           ref: ref,
           websocket: nil,
           status: nil,
           resp_headers: [],
           early_data: ""
       }}
    else
      {:error, reason} -> {:error, reason}
      {:error, _conn, reason} -> {:error, reason}
    end
  end

  defp retry(state) do
    if state.conn, do: Mint.HTTP.close(state.conn)
    delay = Enum.at(@backoff_ms, state.attempt, List.last(@backoff_ms))
    Process.send_after(self(), :connect, delay)
    set_available(false)

    # Calls in flight get no answer on a new connection
    for {_id, {from, timer, _kind}} <- state.calls do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, :disconnected})
    end

    Status.update(%{home_assistant: :disconnected})
    %{state | conn: nil, websocket: nil, attempt: state.attempt + 1, calls: %{}, synced?: false}
  end

  defp handle_response({:status, ref, status}, %{ref: ref} = state), do: %{state | status: status}

  defp handle_response({:headers, ref, headers}, %{ref: ref} = state),
    do: %{state | resp_headers: headers}

  defp handle_response({:done, ref}, %{ref: ref, websocket: nil} = state) do
    case Mint.WebSocket.new(state.conn, ref, state.status, state.resp_headers) do
      {:ok, conn, websocket} ->
        early_data = state.early_data
        state = %{state | conn: conn, websocket: websocket, early_data: ""}

        if early_data == "",
          do: state,
          else: handle_response({:data, ref, early_data}, state)

      {:error, conn, reason} ->
        Logger.warning("Home Assistant refused the websocket: #{inspect(reason)}")
        retry(%{state | conn: conn})
    end
  end

  defp handle_response({:data, ref, data}, %{ref: ref, websocket: websocket} = state)
       when websocket != nil do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        Enum.reduce(frames, %{state | websocket: websocket}, &handle_frame/2)

      {:error, websocket, reason} ->
        Logger.warning("Can't decode a Home Assistant frame: #{inspect(reason)}")
        %{state | websocket: websocket}
    end
  end

  # Home Assistant's first frame (`auth_required`) can arrive in the same
  # packet as the upgrade response; Mint then returns it before `:done`
  defp handle_response({:data, ref, data}, %{ref: ref, websocket: nil} = state),
    do: %{state | early_data: state.early_data <> data}

  defp handle_response(_response, state), do: state

  defp handle_frame({:text, text}, state) do
    case JSON.decode(text) do
      {:ok, message} -> handle_message(message, state)
      {:error, _} -> state
    end
  end

  defp handle_frame({:ping, data}, state), do: send_frame(state, {:pong, data})

  defp handle_frame({:close, _code, reason}, state) do
    Logger.warning("Home Assistant closed the connection: #{inspect(reason)}")
    retry(state)
  end

  defp handle_frame(_frame, state), do: state

  ## Home Assistant's protocol

  defp handle_message(%{"type" => "auth_required", "ha_version" => version}, state) do
    send_frame(
      %{state | version: version},
      {:text, JSON.encode!(%{"type" => "auth", "access_token" => state.config[:token]})}
    )
  end

  defp handle_message(%{"type" => "auth_ok"}, state) do
    Logger.info("Connected to Home Assistant #{state.version}")
    Status.update(%{home_assistant: :connected, ha_version: state.version})
    Process.send_after(self(), :ping, @ping_ms)

    Enum.reduce(connect_commands(), %{state | attempt: 0}, &send_command(&2, &1))
  end

  defp handle_message(%{"type" => "auth_invalid", "message" => message}, state) do
    Logger.error("Home Assistant refused the token: #{message}")
    Status.update(%{home_assistant: :unauthorized})
    # A wrong token doesn't fix itself quickly
    retry(%{state | attempt: length(@backoff_ms)})
  end

  defp handle_message(%{"id" => @get_states, "success" => true, "result" => states}, state) do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, Enum.map(states, &{&1["entity_id"], compact(&1)}))
    first? = not state.synced?
    set_available(true)
    state = %{state | synced?: true} |> refresh_inventory() |> refresh_updates()
    if first?, do: notify(:ha_ready)
    state
  end

  defp handle_message(%{"id" => id, "success" => true, "result" => entries}, state)
       when id == @entity_registry or id == state.registry_request do
    registry = Map.new(entries, &{&1["entity_id"], Map.take(&1, ["platform", "device_id"])})
    %{state | entity_registry: registry} |> refresh_inventory() |> refresh_updates()
  end

  defp handle_message(%{"id" => @device_registry, "success" => true, "result" => devices}, state) do
    registry = Map.new(devices, &{&1["id"], Map.take(&1, ["name", "name_by_user"])})
    refresh_inventory(%{state | device_registry: registry})
  end

  # Registries need an admin token; without them the inventory has no
  # integration and uses friendly names
  defp handle_message(%{"id" => id, "success" => false, "error" => error}, state)
       when id in [@entity_registry, @device_registry] or id == state.registry_request do
    Logger.info("Home Assistant registry not available: #{error["message"]}")
    state
  end

  # render_template is a subscription. Its success reply only acknowledges
  # setup. Consume exactly the first render, then close the subscription.
  defp handle_message(%{"type" => "result", "id" => id, "success" => true}, state)
       when elem(:erlang.map_get(id, state.calls), 2) == :battery_reports,
       do: state

  defp handle_message(%{"type" => "event", "id" => id} = message, state)
       when elem(:erlang.map_get(id, state.calls), 2) == :battery_reports do
    {{from, timer, _}, calls} = Map.pop(state.calls, id)
    Process.cancel_timer(timer)

    case message["event"] do
      %{"result" => result} -> GenServer.reply(from, {:ok, result})
      _ -> GenServer.reply(from, {:error, :render_failed})
    end

    unsubscribe(%{state | calls: calls}, id)
  end

  # The result of a service call or command
  defp handle_message(%{"id" => id, "type" => "result"} = message, state)
       when is_map_key(state.calls, id) do
    {{from, timer, kind}, calls} = Map.pop(state.calls, id)
    Process.cancel_timer(timer)

    reply =
      case {kind, message} do
        {:service, %{"success" => true}} -> :ok
        {:command, %{"success" => true} = result} -> {:ok, result["result"]}
        {_, %{"error" => %{"code" => code, "message" => text}}} -> {:error, {kind, code, text}}
        _ -> {:error, :failed}
      end

    GenServer.reply(from, reply)
    %{state | calls: calls}
  end

  # An entity was added, changed or removed in the registry: read it again
  # (once, after a quiet moment)
  defp handle_message(%{"type" => "event", "id" => @subscribe_registry}, state) do
    if state.registry_timer,
      do: state,
      else: %{
        state
        | registry_timer: Process.send_after(self(), :refresh_registry, @registry_refresh_ms)
      }
  end

  defp handle_message(%{"type" => "event", "event" => %{"data" => data}}, state) do
    case data do
      %{"entity_id" => entity_id, "new_state" => nil} ->
        :ets.delete(@table, entity_id)
        state |> maybe_refresh_updates(entity_id) |> schedule_inventory()

      %{"entity_id" => entity_id, "new_state" => new_state} ->
        new? = not :ets.member(@table, entity_id)
        :ets.insert(@table, {entity_id, compact(new_state)})
        state = maybe_refresh_updates(state, entity_id)
        if new?, do: schedule_inventory(state), else: state

      _ ->
        state
    end
  end

  defp handle_message(_message, state), do: state

  defp compact(state),
    do:
      Map.take(state, [
        "entity_id",
        "state",
        "attributes",
        "last_changed",
        "last_updated",
        "last_reported"
      ])

  @doc false
  # The commands sent right after authenticating, ids increasing
  def connect_commands do
    [
      %{"id" => @get_states, "type" => "get_states"},
      %{"id" => @subscribe, "type" => "subscribe_events", "event_type" => "state_changed"},
      %{
        "id" => @subscribe_registry,
        "type" => "subscribe_events",
        "event_type" => "entity_registry_updated"
      },
      %{"id" => @entity_registry, "type" => "config/entity_registry/list"},
      %{"id" => @device_registry, "type" => "config/device_registry/list"}
    ]
  end

  # An entity appeared or disappeared: rebuild the inventory once things
  # are quiet (a new integration adds its entities one by one)
  defp schedule_inventory(%{inventory_timer: nil} = state),
    do: %{
      state
      | inventory_timer: Process.send_after(self(), :refresh_inventory, @inventory_refresh_ms)
    }

  defp schedule_inventory(state), do: state

  defp refresh_inventory(%{synced?: false} = state), do: state

  defp refresh_inventory(state) do
    states = :ets.tab2list(@table) |> Enum.map(&elem(&1, 1))
    inventory = Inventory.build(states, state.entity_registry, state.device_registry)

    if state.inventory && state.inventory.hash != inventory.hash, do: notify(:inventory_changed)
    %{state | inventory: inventory}
  end

  defp maybe_refresh_updates(state, "update." <> _), do: refresh_updates(state)
  defp maybe_refresh_updates(state, _entity_id), do: state

  defp refresh_updates(%{synced?: false} = state), do: state

  defp refresh_updates(state) do
    states = :ets.match_object(@table, {:_, :_}) |> Enum.map(&elem(&1, 1))
    updates = Updates.build(states, state.entity_registry)

    unchanged? = state.updates != nil and state.updates.hash == updates.hash

    if unchanged? and state.settled_updates != nil do
      state
    else
      # Wait until they stop changing
      if state.updates_timer, do: Process.cancel_timer(state.updates_timer)
      timer = Process.send_after(self(), :updates_settled, state.updates_settle_ms)
      %{state | updates: updates, updates_timer: timer}
    end
  end

  # Tells the platform link, if it runs
  defp notify(event) do
    case Process.whereis(OpgewektAgent.Platform.Link) do
      nil -> :ok
      pid -> send(pid, {:home_assistant, event})
    end
  end

  defp unsubscribe(state, id) do
    send_command(state, %{"type" => "unsubscribe_events", "subscription" => id})
  end

  # Sends a command whose result a caller waits for
  defp start_call(state, from, kind, command) do
    id = state.next_id
    timeout = if kind == :battery_reports, do: 1_000, else: 30_000
    timer = Process.send_after(self(), {:call_timeout, id}, timeout)
    send_command(%{state | calls: Map.put(state.calls, id, {from, timer, kind})}, command)
  end

  defp send_command(state, command) do
    {id, state} =
      case command do
        %{"id" => id} -> {id, state}
        _ -> {state.next_id, %{state | next_id: state.next_id + 1}}
      end

    send_frame(state, {:text, JSON.encode!(Map.put(command, "id", id))})
  end

  defp send_frame(%{websocket: nil} = state, _frame), do: state

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      %{state | websocket: websocket, conn: conn}
    else
      {:error, %Mint.WebSocket{} = websocket, reason} ->
        Logger.warning("Can't send to Home Assistant: #{inspect(reason)}")
        %{state | websocket: websocket}

      {:error, conn, reason} ->
        Logger.warning("Can't send to Home Assistant: #{inspect(reason)}")
        retry(%{state | conn: conn})
    end
  end
end
