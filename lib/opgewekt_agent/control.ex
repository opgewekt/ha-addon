defmodule OpgewektAgent.Control do
  @moduledoc """
  The control loop (brief sections 3 and 13.5): every 10 s it reads the
  grid and the battery, picks the battery's mode with
  `OpgewektAgent.Control.Decision` from the current plan slot, the safety
  limits and the quarter hour's import (`OpgewektAgent.Control.Budget`),
  and, with the `control` option `on`, runs the mode's script.

  * A battery is controlled only when the config lists it with the
    `battery_modes` test passed and a `mode_normal` mapped (brief 13.4).
  * A changed mode is written at once; a mode other than `normal` again
    every 30 s (keep-alive).
  * `normal` is written only to undo a mode the box set itself: without a
    plan the box doesn't override what the inverter or a person does.
  * `dry_run` decides and logs, but writes nothing; `off` only watches.
  * Before a mode other than `normal`, `normal` is remembered in the store
    (`:restore`), so a restart puts the battery back
    (`OpgewektAgent.Platform.Link`).
  * Records events: `battery_mode_changed`, `fallback_entered` /
    `fallback_left`, `safe_stop_entered` / `safe_stop_left`,
    `safety_limit_hit` (the peak guard stepped in, once per quarter hour).
  """
  use GenServer

  require Logger

  alias OpgewektAgent.{Events, Status, Store}
  alias OpgewektAgent.Control.{Budget, Decision}
  alias OpgewektAgent.Telemetry.Sources

  @tick_ms 10_000
  @keepalive_s 30
  @missing_after_s 60
  @default_charge_w 2_500

  @doc """
  Options: `:control` (`off`, `dry_run`, `on`), and for tests `:store`,
  `:events`, `:status`, `:state_fun`, `:available_fun`, `:activate`,
  `:clock` (a function returning now), `:auto` and `:name`.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Runs one control cycle now (tests; the loop runs every 10 s)."
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @doc "The edge mode for the heartbeat: `following_plan`, `fallback` or `unknown`."
  def edge_mode(server \\ __MODULE__) do
    GenServer.call(server, :edge_mode)
  catch
    :exit, _ -> "unknown"
  end

  ## Server

  @impl true
  def init(opts) do
    now_fun = Keyword.get(opts, :clock, &DateTime.utc_now/0)
    now = now_fun.()

    state = %{
      control: Keyword.get(opts, :control, "off"),
      store: Keyword.get(opts, :store, Store),
      events: Keyword.get(opts, :events, Events),
      status: Keyword.get(opts, :status, Status),
      state_fun: Keyword.get(opts, :state_fun, &OpgewektAgent.HA.state/1),
      available_fun: Keyword.get(opts, :available_fun, &OpgewektAgent.HA.available?/0),
      activate: Keyword.get(opts, :activate, &OpgewektAgent.HA.activate/1),
      now_fun: now_fun,
      budget: Budget.new(now),
      # The mode the box set (nil: it hasn't touched the battery)
      applied: nil,
      written_at: nil,
      decision: nil,
      edge_mode: nil,
      grid_seen_at: now,
      soc_seen_at: now,
      # The last known readings, used for up to a minute when one is missing
      last_grid_w: nil,
      last_battery_w: nil,
      last_soc: nil,
      charge_w: @default_charge_w,
      guarded_quarter: nil
    }

    if Keyword.get(opts, :auto, true), do: Process.send_after(self(), :tick, @tick_ms)
    status(state, %{control: state.control})
    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, cycle(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:tick, _from, state) do
    state = cycle(state)
    {:reply, state.decision, state}
  end

  def handle_call(:edge_mode, _from, %{control: "off"} = state), do: {:reply, "unknown", state}

  def handle_call(:edge_mode, _from, state) do
    edge =
      case state.edge_mode do
        :following_plan -> "following_plan"
        mode when mode in [:fallback, :safe_stop] -> "fallback"
        nil -> "unknown"
      end

    {:reply, edge, state}
  end

  ## The cycle

  defp cycle(state) do
    now = state.now_fun.()
    config = Store.get(state.store, :config)

    case battery(config) do
      nil ->
        # Nothing to control: no battery that passed its mode test
        %{state | edge_mode: nil, decision: nil}

      battery ->
        readings = read(config, battery, state)
        state = seen(state, readings, now)
        state = %{state | budget: Budget.add(state.budget, readings.grid_w, now)}
        state = learn_charge_w(state, readings)

        input = %{
          readings_ok: readings_ok?(state, now),
          slot: current_slot(Store.get(state.store, :plan), now),
          soc: state.last_soc,
          min_soc: get_in(config, ["payload", "safety", "min_soc_pct"]),
          cap_w: get_in(config, ["payload", "safety", "max_grid_import_w"]),
          used_wh: state.budget.used_wh,
          remaining_h: Budget.remaining_h(state.budget, now),
          idle_grid_w: idle_grid_w(state),
          charge_w: state.charge_w,
          modes: battery.modes
        }

        decision = Decision.decide(input)

        state
        |> edge_events(decision)
        |> guard_event(decision, input)
        |> apply_mode(decision, battery, now)
        |> Map.put(:decision, decision)
        |> report(decision, input)
    end
  end

  # The controllable battery: active in the config, battery_modes passed,
  # mode_normal mapped
  defp battery(%{"payload" => %{"assets" => assets}}) when is_list(assets) do
    Enum.find_value(assets, fn asset ->
      entities = asset["entities"] || %{}

      if asset["kind"] == "battery" and "battery_modes" in (asset["passed_tests"] || []) and
           is_map(entities["mode_normal"]) do
        modes =
          for {"mode_" <> mode, %{"entity_id" => entity}} <- entities,
              into: %{},
              do: {mode, entity}

        %{asset: asset, entities: modes, modes: Map.keys(modes)}
      end
    end)
  end

  defp battery(_config), do: nil

  defp read(config, battery, state) do
    sources = Sources.from_config(config)
    value = fn kind_or_id, metric -> value(sources, kind_or_id, metric, state) end
    available? = state.available_fun.()

    %{
      grid_w: if(available?, do: value.({:kind, "grid_meter"}, "power")),
      battery_w: if(available?, do: value.({:id, battery.asset["id"]}, "power")),
      soc: if(available?, do: value.({:id, battery.asset["id"]}, "soc"))
    }
  end

  defp value(sources, selector, metric, state) do
    source =
      Enum.find(sources, fn source ->
        source.metric == metric and
          case selector do
            {:kind, kind} -> source.kind == kind
            {:id, id} -> source.asset_id == id
          end
      end)

    with %{} <- source, {:ok, value} <- Sources.value(source, state.state_fun) do
      value
    else
      _ -> nil
    end
  end

  defp seen(state, readings, now) do
    state
    |> then(
      &if(is_number(readings.grid_w),
        do: %{&1 | grid_seen_at: now, last_grid_w: readings.grid_w},
        else: &1
      )
    )
    |> then(
      &if(is_number(readings.soc), do: %{&1 | soc_seen_at: now, last_soc: readings.soc}, else: &1)
    )
    |> then(
      &if(is_number(readings.battery_w), do: %{&1 | last_battery_w: readings.battery_w}, else: &1)
    )
  end

  defp readings_ok?(state, now) do
    DateTime.diff(now, state.grid_seen_at) <= @missing_after_s and
      DateTime.diff(now, state.soc_seen_at) <= @missing_after_s and
      is_number(state.last_grid_w) and is_number(state.last_soc)
  end

  # What the grid would carry with the battery idle; missing battery power
  # counts as idle
  defp idle_grid_w(%{last_grid_w: grid, last_battery_w: battery}) when is_number(grid),
    do: grid - if(is_number(battery), do: battery, else: 0)

  defp idle_grid_w(_state), do: 0

  # While charging from the grid, learn what the charge script really draws
  defp learn_charge_w(%{applied: "charge"} = state, %{battery_w: battery})
       when is_number(battery) and battery > 500,
       do: %{state | charge_w: round(state.charge_w * 0.8 + battery * 0.2)}

  defp learn_charge_w(state, _readings), do: state

  @doc false
  def current_slot(%{"slots" => slots} = plan, now) when is_list(slots) do
    expired? =
      case DateTime.from_iso8601(plan["expires_at"] || "") do
        {:ok, expires, _} -> DateTime.compare(now, expires) != :lt
        _ -> false
      end

    if expired? do
      nil
    else
      Enum.find(slots, fn slot ->
        case DateTime.from_iso8601(slot["t"] || "") do
          {:ok, t, _} ->
            DateTime.compare(t, now) != :gt and DateTime.diff(now, t) < 900

          _ ->
            false
        end
      end)
    end
  end

  def current_slot(_plan, _now), do: nil

  ## Writing

  defp apply_mode(%{control: "off"} = state, _decision, _battery, _now), do: state

  defp apply_mode(%{control: "dry_run"} = state, %{mode: mode} = decision, _battery, _now) do
    if mode != state.applied do
      Logger.info("dry_run: would put the battery in #{mode} (#{decision.reason})")
      record(state, "battery_mode_changed", mode_payload(state.applied, decision, true), "info")
    end

    %{state | applied: mode}
  end

  defp apply_mode(state, %{mode: mode} = decision, battery, now) do
    changed? = mode != state.applied
    # Normal only undoes what the box did itself
    untouched? = is_nil(state.applied) and mode == "normal"

    keepalive? =
      mode != "normal" and not is_nil(state.written_at) and
        DateTime.diff(now, state.written_at) >= @keepalive_s

    cond do
      untouched? ->
        state

      changed? or keepalive? ->
        write(state, mode, decision, battery, now, changed?)

      true ->
        state
    end
  end

  defp write(state, mode, decision, battery, now, changed?) do
    entity = battery.entities[mode]

    # A restart puts the battery back in normal
    restore = if mode == "normal", do: nil, else: %{"entity_id" => battery.entities["normal"]}
    :ok = Store.put(state.store, :restore, restore)

    case state.activate.(entity) do
      :ok ->
        if changed? do
          Logger.info("Battery in #{mode} (#{decision.reason})")

          record(
            state,
            "battery_mode_changed",
            mode_payload(state.applied, decision, false),
            "info"
          )
        end

        %{state | applied: mode, written_at: now}

      {:error, reason} ->
        Logger.error("Can't put the battery in #{mode}: #{inspect(reason)}")
        state
    end
  end

  defp mode_payload(from, decision, dry_run?) do
    %{"from" => from, "to" => decision.mode, "reason" => decision.reason, "dry_run" => dry_run?}
  end

  ## Events and status

  defp edge_events(state, %{edge_mode: edge}) do
    if edge != state.edge_mode and not is_nil(state.edge_mode) do
      for {kind, severity} <- left(state.edge_mode) ++ entered(edge),
          do: record(state, kind, %{}, severity)
    end

    %{state | edge_mode: edge}
  end

  defp entered(:fallback), do: [{"fallback_entered", "warning"}]
  defp entered(:safe_stop), do: [{"safe_stop_entered", "warning"}]
  defp entered(_edge), do: []

  defp left(:fallback), do: [{"fallback_left", "info"}]
  defp left(:safe_stop), do: [{"safe_stop_left", "info"}]
  defp left(_edge), do: []

  # Once per quarter hour, when the peak guard had to step in
  defp guard_event(state, %{reason: "peak_guard"}, input) do
    quarter = state.budget.quarter_start

    if state.guarded_quarter != quarter do
      record(
        state,
        "safety_limit_hit",
        %{
          "limit" => "max_grid_import_w",
          "cap_w" => input.cap_w,
          "used_wh" => round(input.used_wh),
          "quarter" => DateTime.to_iso8601(quarter)
        },
        "warning"
      )

      %{state | guarded_quarter: quarter}
    else
      state
    end
  end

  defp guard_event(state, _decision, _input), do: state

  # With control off the loop only watches: no events
  defp record(%{control: "off"}, _kind, _payload, _severity), do: :ok

  defp record(state, kind, payload, severity) do
    if state.events && GenServer.whereis(state.events),
      do: Events.record(state.events, kind, payload, severity)

    :ok
  end

  defp report(state, decision, input) do
    status(state, %{
      control: state.control,
      edge_mode: decision.edge_mode,
      battery_mode: decision.mode,
      battery_reason: decision.reason,
      quarter_import_wh: round(input.used_wh),
      quarter_limit_wh: if(is_number(input.cap_w), do: round(Budget.limit_wh(input.cap_w)))
    })

    state
  end

  defp status(%{status: nil}, _changes), do: :ok

  defp status(state, changes) do
    if GenServer.whereis(state.status), do: Status.update(state.status, changes)
    :ok
  end
end
