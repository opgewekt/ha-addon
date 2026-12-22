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
  * For the `sma_sbse` adapter even `normal` is a local P1-based power
    setpoint, regulated every 2 s between the regular cycles. For other adapters `normal` is written only to undo a mode the box set itself: without a
    plan the box doesn't override what the inverter or a person does.
  * `dry_run` decides and logs, but writes nothing; `off` only watches.
  * Before a mode other than `normal`, `normal` is remembered in the store
    (`:restore`), so a restart puts the battery back
    (`OpgewektAgent.Platform.Link`).
  * Records events: `battery_mode_changed`, `fallback_entered` /
    `fallback_left`, `safe_stop_entered` / `safe_stop_left`,
    `safety_limit_hit` (the peak guard stepped in, once per quarter hour),
    `ev_session_started` / `ev_session_stopped` (with the `reason`).
  * The car follows the charging schedule the plan carries
    (`OpgewektAgent.Control.Ev`).
  """
  use GenServer

  require Logger

  alias OpgewektAgent.{Events, Status, Store}
  alias OpgewektAgent.Control.{Budget, Decision, Ev, Stability, SunnyBoy}
  alias OpgewektAgent.Telemetry.Sources

  @tick_ms 10_000
  @sbse_tick_ms 2_000
  @keepalive_s 30
  @missing_after_s 60
  @default_charge_w 2_500

  @doc """
  Options: `:control` (`off`, `dry_run`, `on`), and for tests `:store`,
  `:events`, `:status`, `:state_fun`, `:available_fun`, `:activate`,
  `:set_number`, `:switch`, `:clock` (a function returning now), `:auto`
  and `:name`.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Leaves an asset alone while a commissioning test runs on it (brief
  section 5); `resume/2` takes it back.
  """
  def pause(server \\ __MODULE__, asset_id),
    do: GenServer.call(server, {:pause, asset_id}, 40_000)

  @doc "Takes an asset back after its test; it starts again from normal."
  def resume(server \\ __MODULE__, asset_id), do: GenServer.cast(server, {:resume, asset_id})

  @doc "Runs one control cycle now (tests; the loop runs every 10 s)."
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @doc """
  The controlled charger's state for the platform's live readings (box
  protocol 4.6, `ev`) as of the last control cycle: a list with one map,
  or empty without a controlled charger or Home Assistant.
  """
  def ev_live(server \\ __MODULE__) do
    GenServer.call(server, :ev_live)
  catch
    :exit, _ -> []
  end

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
      activate: Keyword.get(opts, :activate, &OpgewektAgent.HA.activate/2),
      set_number: Keyword.get(opts, :set_number, &OpgewektAgent.HA.set_number/2),
      switch: Keyword.get(opts, :switch, &OpgewektAgent.HA.switch/2),
      ev: %Ev{},
      # The charger's state for live readings (Ev.live/2), nil without one
      ev_live: nil,
      stability: %Stability{},
      # Assets under a commissioning test: left alone
      paused: MapSet.new(),
      # What the grid would carry with the battery idle (careful estimate)
      idle_estimate: nil,
      now_fun: now_fun,
      budget: Budget.new(now),
      # The mode the box set (nil: it hasn't touched the battery)
      applied: nil,
      written_at: nil,
      # The grid target last written with charge (a grid-target battery)
      written_grid_w: nil,
      written_power_w: nil,
      written_export_w: nil,
      written_setpoint_w: nil,
      sbse_startup: nil,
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
    deadline = System.monotonic_time(:millisecond) + @tick_ms
    Process.send_after(self(), :tick, @tick_ms)
    state = cycle(state)
    if match?(%{setpoint_w: _}, state.decision), do: schedule_sbse(deadline)
    {:noreply, state}
  end

  # Extra battery-only cycles. Never accelerate the EV or another adapter,
  # and never queue a backlog if Home Assistant takes a long time to reply.
  def handle_info({:sbse_tick, deadline}, state) do
    config = Store.get(state.store, :config)

    with true <- System.monotonic_time(:millisecond) < deadline,
         %{asset: asset} = battery <- battery(config),
         true <- SunnyBoy.enabled?(asset) do
      state = battery_cycle(state, config, state.now_fun.(), battery)
      schedule_sbse(deadline)
      {:noreply, state}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # After a test the device is back in its normal state (the battery in
  # normal, the car's current as before): start from there
  @impl true
  def handle_cast({:resume, asset_id}, state) do
    state = %{
      state
      | paused: MapSet.delete(state.paused, asset_id),
        applied: if(state.applied, do: "normal"),
        written_setpoint_w: nil,
        sbse_startup: nil,
        stability: %Stability{},
        ev: %{state.ev | last_write_at: state.now_fun.()}
    }

    {:noreply, state}
  end

  @impl true
  def handle_call({:pause, asset_id}, _from, state) do
    # Drain any in-flight control write before commissioning starts.
    Logger.info("Control leaves #{asset_id} alone during its test")
    {:reply, :ok, %{state | paused: MapSet.put(state.paused, asset_id)}}
  end

  def handle_call(:tick, _from, state) do
    state = cycle(state)
    {:reply, state.decision, state}
  end

  def handle_call(:ev_live, _from, state),
    do: {:reply, if(state.ev_live, do: [state.ev_live], else: []), state}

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

  defp schedule_sbse(deadline) do
    if System.monotonic_time(:millisecond) + @sbse_tick_ms < deadline,
      do: Process.send_after(self(), {:sbse_tick, deadline}, @sbse_tick_ms)
  end

  ## The cycle

  defp cycle(state) do
    now = state.now_fun.()
    config = Store.get(state.store, :config)
    state = battery_cycle(state, config, now, battery(config))
    ev_cycle(state, config, now)
  end

  defp battery_cycle(state, config, now, candidate) do
    case candidate do
      nil ->
        # No battery that passed its mode test; the quarter hour's budget
        # is still tracked for the car
        grid_w = grid_reading(config, state)

        %{
          state
          | edge_mode: nil,
            decision: nil,
            sbse_startup: nil,
            budget: Budget.add(state.budget, grid_w, now),
            last_grid_w: grid_w,
            idle_estimate: grid_w
        }

      battery ->
        readings = read(config, battery, state, now)
        state = seen(state, readings, now)
        state = %{state | budget: Budget.add(state.budget, readings.grid_w, now)}
        state = learn_charge_w(state, readings)

        stability = Stability.observe(state.stability, current_idle_w(state), now)
        idle_estimate = Stability.idle_estimate(stability, current_idle_w(state))
        state = %{state | stability: stability, idle_estimate: idle_estimate}

        input = %{
          readings_ok: readings_ok?(state, now),
          slot: current_slot(Store.get(state.store, :plan), now),
          soc: state.last_soc,
          min_soc: get_in(config, ["payload", "safety", "min_soc_pct"]),
          cap_w: get_in(config, ["payload", "safety", "max_grid_import_w"]),
          used_wh: state.budget.used_wh,
          remaining_h: Budget.remaining_h(state.budget, now),
          idle_grid_w: idle_estimate,
          charge_w: state.charge_w,
          modes: battery.modes,
          grid_target: battery.grid_target
        }

        asset_id = battery.asset["id"]

        {decision, stability, startup} =
          if SunnyBoy.enabled?(battery.asset) do
            # A cached selling/charging slot must not survive loss of the link.
            input = if connected?(state.status), do: input, else: %{input | slot: nil}

            feedback = %{
              previous: state.written_setpoint_w,
              mode: state.applied,
              written_at: state.written_at,
              now: now
            }

            phase =
              case state.sbse_startup do
                {^asset_id, phase} -> phase
                _ -> nil
              end

            {decision, phase} = SunnyBoy.cycle(battery.asset, input, readings, feedback, phase)
            {decision, stability, if(phase, do: {asset_id, phase})}
          else
            {decision, stability} = planned_mode(state, battery, input, now)
            {decision, stability, nil}
          end

        paused? = paused?(state, asset_id, "battery_modes")

        %{state | stability: if(paused?, do: state.stability, else: stability)}
        |> edge_events(decision)
        |> guard_event(decision, input)
        |> then(&if(paused?, do: &1, else: apply_battery(&1, decision, battery, now, startup)))
        |> Map.put(:decision, decision)
        |> report(decision, input)
    end
  end

  defp apply_battery(state, decision, battery, now, startup) do
    state = apply_mode(state, decision, battery, now)
    # Start the clock only on a successful write. A timeout must keep
    # requesting idle even if HA rejected the stop.
    if state.written_setpoint_w == decision[:setpoint_w] or match?({_, {:cooldown, _}}, startup) do
      %{state | sbse_startup: startup}
    else
      state
    end
  end

  defp connected?(nil), do: false

  defp connected?(status),
    do: GenServer.whereis(status) != nil and Status.get(status).connection == :connected

  defp planned_mode(state, battery, input, now) do
    {decision, stability} =
      Stability.stabilize(
        state.stability,
        Decision.decide(input),
        state.budget.quarter_start,
        now
      )

    decision =
      decision
      |> Map.put(:grid_w, grid_target_w(decision, battery, input))
      |> Map.put(:power_w, Decision.discharge_power_w(decision, input))
      |> then(&Map.put(&1, :export_w, export_target_w(&1, battery, input)))

    {decision, stability}
  end

  # The controllable battery: active in the config, battery_modes passed,
  # mode_normal mapped
  defp battery(%{"payload" => %{"assets" => assets}}) when is_list(assets) do
    Enum.find_value(assets, fn asset ->
      entities = asset["entities"] || %{}

      if asset["kind"] == "battery" and "battery_modes" in (asset["passed_tests"] || []) and
           is_map(entities["mode_normal"]) and
           (not SunnyBoy.enabled?(asset) or SunnyBoy.configured?(asset)) do
        modes =
          for {"mode_" <> mode, %{"entity_id" => entity}} <- entities,
              into: %{},
              do: {mode, entity}

        %{
          asset: asset,
          entities: modes,
          modes: Map.keys(modes),
          grid_target: get_in(asset, ["specs", "charges_to_grid_target"]) == true
        }
      end
    end)
  end

  defp battery(_config), do: nil

  # The grid import to hold while charging a grid-target battery: what the
  # rest of the quarter hour allows under the cap; nil otherwise (a fixed
  # charge script gets no target)
  defp grid_target_w(%{mode: "charge"}, %{grid_target: true}, %{cap_w: cap} = input)
       when is_number(cap),
       do: round(Decision.charge_target_w(input))

  defp grid_target_w(_decision, _battery, _input), do: nil

  # Selling with a grid-target battery (SMA's GridWSpt): the export to hold,
  # the planned discharge minus what the house takes with the battery idle.
  # Rounded to 100 W so a busy house doesn't rewrite it every cycle
  defp export_target_w(%{power_w: power_w}, %{grid_target: true}, input)
       when is_number(power_w),
       do: round(max(power_w - max(input.idle_grid_w || 0, 0), 0) / 100) * 100

  defp export_target_w(_decision, _battery, _input), do: nil

  defp grid_reading(config, state) do
    if state.available_fun.() do
      config |> Sources.from_config() |> value({:kind, "grid_meter"}, "power", state)
    end
  end

  ## The car

  # The controllable charger: active, ev_current_limit passed, a current
  # limit mapped
  defp charger(%{"payload" => %{"assets" => assets}}) when is_list(assets) do
    Enum.find(assets, fn asset ->
      asset["kind"] == "ev_charger" and "ev_current_limit" in (asset["passed_tests"] || []) and
        is_map(get_in(asset, ["entities", "current_limit"]))
    end)
  end

  defp charger(_config), do: nil

  # A restarted controller must also respect pending stop verification.
  defp paused?(state, id, type) do
    id in state.paused or match?(%{"test_type" => ^type}, Store.get(state.store, :test_restore))
  end

  defp ev_cycle(state, config, now) do
    charger = charger(config)

    if charger && paused?(state, charger["id"], "ev_current_limit"),
      do: %{state | ev_live: nil},
      else: ev_cycle(state, config, charger, now)
  end

  defp ev_cycle(state, config, charger, now) do
    case {charger, state.available_fun.()} do
      {%{} = charger, true} ->
        entities = charger["entities"]
        specs = charger["specs"] || %{}
        plan = Store.get(state.store, :plan)

        input = %{
          now: now,
          status: entity_state(state, entities["status"]),
          connected: connected(state, entities["connected"]),
          setpoint_a: entity_number(state, entities["current_limit"]),
          actual_a: entity_number(state, entities["current"]),
          car_w: config |> Sources.from_config() |> value({:id, charger["id"]}, "power", state),
          plan: ev_targets(current_slot(plan, now)),
          schedule: ev_schedule(plan, now),
          min_a: specs["min_current_a"] || 6,
          max_a: specs["max_current_a"] || 16,
          phases: specs["phases"] || 3,
          has_switch: is_map(entities["charge_switch"]),
          cap_w: get_in(config, ["payload", "safety", "max_grid_import_w"]),
          used_wh: state.budget.used_wh,
          remaining_h: Budget.remaining_h(state.budget, now),
          # The car's room excludes what the battery delivers: the battery
          # only covers what the car pushes over the cap
          grid_w: state.idle_estimate || state.last_grid_w
        }

        {ev, actions} = Ev.decide(state.ev, input)
        live = ev |> Ev.live(input) |> Map.put("asset_id", charger["id"])
        state = %{state | ev: ev, ev_live: live}

        Enum.reduce(actions, state, &ev_action(&2, &1, entities, input))
        |> ev_status(input, ev)

      _ ->
        %{state | ev_live: nil}
    end
  end

  defp ev_targets(%{"ev" => ev}) when is_map(ev), do: ev
  defp ev_targets(_slot), do: nil

  # The charging schedule of a plan that runs now: its windows in UTC, or
  # whether the site ignores it; nil without one (no plan, an expired plan
  # or one from before schedules)
  @doc false
  def ev_schedule(plan, now) do
    with %{} <- current_slot(plan, now),
         %{"follow_schedule" => follow} = ev when is_boolean(follow) <- plan["ev"] do
      windows =
        for %{"from" => from, "until" => until, "energy_wh" => wh} <- ev["windows"] || [],
            {:ok, from, _} <- [DateTime.from_iso8601(from)],
            {:ok, until, _} <- [DateTime.from_iso8601(until)],
            is_number(wh),
            do: %{from: from, until: until, energy_wh: wh}

      %{follow: follow, windows: windows}
    else
      _ -> nil
    end
  end

  # Whether a car is plugged into this charger, from the `connected` role (a
  # plug binary sensor, or a charger status sensor); nil when it isn't
  # mapped. A mapped entity that is unavailable counts as not connected: the
  # box leaves a car alone it can't place

  @doc false
  def connected(_state, nil), do: nil

  def connected(state, %{} = mapping) do
    OpgewektAgent.HA.Reading.plugged_in?(entity_state(state, mapping)) == true
  end

  defp entity_state(state, %{"entity_id" => entity_id}) do
    case state.state_fun.(entity_id) do
      %{"state" => value} -> value
      _ -> nil
    end
  end

  defp entity_state(_state, _mapping), do: nil

  defp entity_number(state, %{"entity_ids" => _} = mapping) do
    case OpgewektAgent.HA.Reading.combined(mapping, state.state_fun) do
      {:ok, amps} -> amps
      :missing -> nil
    end
  end

  defp entity_number(state, mapping) do
    with value when is_binary(value) <- entity_state(state, mapping),
         {number, _} <- Float.parse(value) do
      number
    else
      _ -> nil
    end
  end

  defp ev_action(%{control: "off"} = state, _action, _entities, _input), do: state

  defp ev_action(%{control: "dry_run"} = state, action, _entities, _input) do
    Logger.info("dry_run: would #{describe(action)}")
    state
  end

  defp ev_action(state, {:set_current, amps} = action, entities, _input) do
    case state.set_number.(entities["current_limit"]["entity_id"], amps) do
      :ok -> Logger.info("Car: #{describe(action)}")
      {:error, reason} -> Logger.error("Can't set the car's current: #{inspect(reason)}")
    end

    state
  end

  defp ev_action(state, action, entities, _input) when action == :start or is_tuple(action) do
    on? = action == :start

    case state.switch.(entities["charge_switch"]["entity_id"], on?) do
      :ok ->
        Logger.info("Car: #{describe(action)}")

        case action do
          :start -> record(state, "ev_session_started", %{}, "info")
          {:stop, reason} -> record(state, "ev_session_stopped", %{"reason" => reason}, "info")
        end

      {:error, reason} ->
        Logger.error("Can't #{describe(action)}: #{inspect(reason)}")
    end

    state
  end

  defp describe({:set_current, amps}), do: "set the car's current to #{amps} A"
  defp describe(:start), do: "start charging the car"
  defp describe({:stop, reason}), do: "stop charging the car (#{reason})"

  defp ev_status(state, input, ev) do
    session =
      case ev.session do
        %{by_box: true} -> "box session"
        %{by_box: false} -> "started by hand"
        nil -> "no session"
      end

    schedule =
      case Ev.schedule_state(ev, input) do
        :no_schedule ->
          "no schedule"

        :ignored ->
          "schedule ignored"

        :outside_window ->
          "outside the schedule"

        {:in_window, until, delivered_wh, energy_wh} ->
          "window until #{Calendar.strftime(until, "%H:%M")} UTC, " <>
            "#{format_kwh(delivered_wh)}/#{format_kwh(energy_wh)} kWh"
      end

    car_status =
      if input.connected == false,
        do: "not at this charger",
        else: input.status || "unknown"

    status(state, %{
      ev: "#{car_status} · #{session} · limit #{format_a(input.setpoint_a)} · #{schedule}"
    })

    state
  end

  defp format_kwh(wh), do: :erlang.float_to_binary(wh / 1000, decimals: 1)

  defp format_a(nil), do: "?"
  defp format_a(amps), do: "#{round(amps)} A"

  defp read(config, battery, state, now) do
    sources = Sources.from_config(config)

    cond do
      not state.available_fun.() ->
        %{grid_w: nil, battery_w: nil, soc: nil}

      SunnyBoy.enabled?(battery.asset) ->
        grid = Enum.find(sources, &(&1.kind == "grid_meter" and &1.metric == "power"))
        SunnyBoy.Readings.read(grid, battery.asset["entities"], state.state_fun, now)

      true ->
        %{
          grid_w: value(sources, {:kind, "grid_meter"}, "power", state),
          battery_w: value(sources, {:id, battery.asset["id"]}, "power", state),
          soc: value(sources, {:id, battery.asset["id"]}, "soc", state)
        }
    end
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

  # What the grid would carry with the battery idle, from the last
  # readings; missing battery power counts as idle
  defp current_idle_w(%{last_grid_w: grid, last_battery_w: battery}) when is_number(grid),
    do: grid - if(is_number(battery), do: battery, else: 0)

  defp current_idle_w(_state), do: nil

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
    if mode != state.applied or decision[:setpoint_w] != state.written_setpoint_w do
      Logger.info(
        "dry_run: would put the battery in #{mode}#{target_text(decision)} (#{decision.reason})"
      )

      record(state, "battery_mode_changed", mode_payload(state.applied, decision, true), "info")
    end

    %{state | applied: mode, written_setpoint_w: decision[:setpoint_w]}
  end

  defp apply_mode(state, %{mode: mode} = decision, battery, now) do
    changed? = mode != state.applied
    # For direct power, normal actively balances P1 even at startup.
    direct? = is_integer(decision[:setpoint_w])
    untouched? = not direct? and is_nil(state.applied) and mode == "normal"

    keepalive? =
      (mode != "normal" or direct?) and not is_nil(state.written_at) and
        DateTime.diff(now, state.written_at) >= @keepalive_s

    # A grid target that moved (the quarter hour's room changed) is written
    # at once, not only with the keep-alive
    target_moved? =
      (direct? and decision.setpoint_w != state.written_setpoint_w) or
        moved?(decision[:grid_w], state.written_grid_w) or
        moved?(decision[:power_w], state.written_power_w) or
        moved?(decision[:export_w], state.written_export_w)

    cond do
      untouched? ->
        state

      changed? or keepalive? or target_moved? ->
        write(state, mode, decision, battery, now, changed?)

      true ->
        state
    end
  end

  defp moved?(target, written) when is_number(target),
    do: is_nil(written) or abs(target - written) >= 250

  defp moved?(_target, _written), do: false

  defp write(state, mode, decision, battery, now, changed?) do
    entity = battery.entities[mode]

    # A restart puts the battery back in normal
    restore =
      if mode != "normal" or (decision[:setpoint_w] || 0) != 0,
        do: %{"entity_id" => battery.entities["normal"]}

    # Direct power can change every two seconds. Avoid rewriting the same
    # restart instruction to the box’s storage on each adjustment.
    if Store.get(state.store, :restore) != restore,
      do: :ok = Store.put(state.store, :restore, restore)

    case run_mode(state, entity, decision) do
      :ok ->
        if changed? do
          Logger.info("Battery in #{mode}#{target_text(decision)} (#{decision.reason})")

          record(
            state,
            "battery_mode_changed",
            mode_payload(state.applied, decision, false),
            "info"
          )
        end

        %{
          state
          | applied: mode,
            written_at: now,
            written_grid_w: decision[:grid_w],
            written_power_w: decision[:power_w],
            written_export_w: decision[:export_w],
            written_setpoint_w: decision[:setpoint_w]
        }

      {:error, reason} ->
        Logger.error("Can't put the battery in #{mode}: #{inspect(reason)}")
        state
    end
  end

  # A mode script with the grid target as its field `grid_w`, the discharge
  # power as `power_w`, export as `export_w` or direct power as `setpoint_w`.
  defp run_mode(state, entity, decision) do
    variables =
      for key <- [:grid_w, :power_w, :export_w, :setpoint_w],
          is_number(decision[key]),
          into: %{},
          do: {Atom.to_string(key), decision[key]}

    if is_function(state.activate, 2),
      do: state.activate.(entity, variables),
      else: state.activate.(entity)
  end

  defp target_text(%{setpoint_w: w}), do: " at #{w} W (+ discharge)"

  defp target_text(%{grid_w: grid_w}) when is_number(grid_w),
    do: " to a grid target of #{grid_w} W"

  defp target_text(%{power_w: power_w}) when is_number(power_w),
    do: " at #{power_w} W"

  defp target_text(_decision), do: ""

  defp mode_payload(from, decision, dry_run?) do
    %{"from" => from, "to" => decision.mode, "reason" => decision.reason, "dry_run" => dry_run?}
    |> then(
      &if(is_number(decision[:grid_w]), do: Map.put(&1, "grid_w", decision.grid_w), else: &1)
    )
    |> then(
      &if(is_number(decision[:power_w]), do: Map.put(&1, "power_w", decision.power_w), else: &1)
    )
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
      battery_mode:
        cond do
          is_number(decision[:setpoint_w]) -> decision.mode <> target_text(decision)
          is_number(decision[:grid_w]) -> "#{decision.mode} (grid #{decision.grid_w} W)"
          true -> decision.mode
        end,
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
