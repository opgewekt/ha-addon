defmodule OpgewektAgent.Control.Ev do
  @moduledoc """
  The car's charging, every control cycle (brief sections 13.5 and 13.6).
  Pure: returns the new state and the actions to take.

  The charging schedule decides when the car charges. The plan carries its
  windows (`schedule`: `%{follow: true, windows: [...]}`, each window
  `%{from:, until:, energy_wh:}` in UTC):

    * **Outside a window** a car that charges is stopped, also one that
      started by itself when it was plugged in or was started by hand.
    * **When a window starts** a plugged-in car that doesn't charge (and
      isn't full) is started. First the current is set, then the switch.
    * **In a window** the car charges until the window ends or it has the
      window's energy (`energy_wh`, measured from the charger's current,
      or its power), then it is stopped. A car stopped by hand in a window
      the box started isn't started again in that window.
    * **Ignoring the schedule** (`follow: false`): the box never stops the
      car; the car charges whenever it is plugged in, until it is full. A
      car the box stopped before is started again.
    * **No schedule** (no plan, or a plan without one): the box doesn't
      start or stop the car.

  **Another charger**: the car's status and switch often come from the
  car itself (its cloud integration), so they report charging wherever it
  is plugged in. With `connected` (whether a car is plugged into this
  charger) mapped, a car that isn't connected here is left alone: no
  start, no stop, no current. Without it the status decides.

  No stop-and-go: sessions start and stop only at those moments, and never
  a new command within a minute of the last one (the charger's state takes
  a while to follow). A car that still reports charging after a stop gets
  the next stop only after 5 minutes: cars controlled through their cloud
  can take minutes to follow.

  **Current** while charging: the plan's current when it plans charging
  now (otherwise the maximum; with the schedule ignored, the current the
  session started with), lowered so the quarter hour stays under the grid
  cap, never below the minimum (the battery covers what is left). Written
  when it differs by at least 1 A, at most once a minute.

  Actions: `{:set_current, amps}`, `:start`, `{:stop, reason}` with reason
  `outside_schedule`, `window_ended` or `energy_reached`.
  """

  @volts 230
  @write_every_s 60
  @settle_s 60
  # A car that still charges after a stop (its cloud connection can take
  # minutes to follow) gets the next stop only after this long
  @stop_again_s 300
  @charging ~w(charging starting)
  @unplugged [nil, "disconnected", "unavailable", "unknown"]

  defstruct session: nil,
            last_write_at: nil,
            last_command_at: nil,
            last_command: nil,
            stopped_by_box: false,
            window: nil,
            last_at: nil

  @type t :: %__MODULE__{}

  @doc """
  Input map:

    * `:now`
    * `:status` - the charger's status (`charging`, `stopped`, `complete`,
      `disconnected`, ...)
    * `:connected` - whether a car is plugged into this charger: `true`,
      `false`, or nil when that isn't mapped (optional)
    * `:setpoint_a` - the current limit now set; `:actual_a` - the current
      the car draws per phase (nil if unknown); `:car_w` - the charger's
      power (nil if unknown)
    * `:plan` - the plan's `ev` targets for now (`%{"mode" => "charge",
      "max_current_a" => 16}`) or nil
    * `:schedule` - `%{follow: boolean, windows: [%{from:, until:,
      energy_wh:}]}` or nil
    * `:min_a`, `:max_a`, `:phases` - the charger's specs
    * `:has_switch` - whether `charge_switch` is mapped
    * `:cap_w`, `:used_wh`, `:remaining_h` - the quarter hour's budget
    * `:grid_w` - grid power now
  """
  @spec decide(t(), map()) :: {t(), [term()]}
  def decide(%__MODULE__{} = state, input) do
    # A car plugged in elsewhere is neither charging nor plugged in here
    here? = Map.get(input, :connected) != false
    charging? = here? and input.status in @charging
    plugged? = here? and input.status not in @unplugged
    window = active_window(input)

    state =
      state
      |> track_energy(input, window, charging?)
      |> track_session(input, window, charging?, plugged?)
      |> forget_stop(plugged?)

    cond do
      start?(state, input, window, charging?, plugged?) ->
        amps = clamp(min(wanted_a(state, input), budget_a(input)), input)

        {%{
           state
           | session: %{by_box: true, limit_a: wanted_a(state, input)},
             stopped_by_box: false,
             last_write_at: input.now,
             last_command_at: input.now,
             last_command: :start
         }, [{:set_current, amps}, :start]}

      reason = stop_reason(state, input, window, charging?) ->
        {%{
           state
           | session: nil,
             stopped_by_box: true,
             last_command_at: input.now,
             last_command: :stop
         }, [{:stop, reason}]}

      charging? ->
        adjust_current(state, input)

      true ->
        {state, []}
    end
  end

  @doc """
  The schedule's state for the status page: `:no_schedule`, `:ignored`,
  `:outside_window`, or `{:in_window, until, delivered_wh, energy_wh}`.
  """
  def schedule_state(%__MODULE__{} = state, input) do
    case {input.schedule, active_window(input)} do
      {nil, _} ->
        :no_schedule

      {%{follow: false}, _} ->
        :ignored

      {_, nil} ->
        :outside_window

      {_, window} ->
        {:in_window, window.until, delivered_wh(state, window), window.energy_wh}
    end
  end

  @doc """
  The charger's state for the platform's live readings (box protocol 4.6,
  `ev`), without its `asset_id`: whether a car is plugged in here and
  charges, its power (from its current when the charger has one) and the
  schedule, in a window with the energy the car took in it.
  """
  def live(%__MODULE__{} = state, input) do
    connected = Map.get(input, :connected)

    plugged =
      cond do
        connected == false -> false
        connected == true -> true
        is_nil(input.status) or input.status in ["unavailable", "unknown"] -> nil
        true -> input.status not in @unplugged
      end

    charging? = connected != false and input.status in @charging

    live = %{
      "status" => input.status,
      "plugged" => plugged,
      "charging" => charging?,
      "power_w" => if(connected == false, do: nil, else: live_w(input))
    }

    case schedule_state(state, input) do
      :no_schedule ->
        Map.put(live, "schedule", "none")

      :ignored ->
        Map.put(live, "schedule", "ignored")

      :outside_window ->
        Map.put(live, "schedule", "outside_window")

      {:in_window, until, delivered_wh, energy_wh} ->
        Map.merge(live, %{
          "schedule" => "in_window",
          "until" => DateTime.to_iso8601(until),
          "energy_wh" => energy_wh,
          "delivered_wh" => Float.round(delivered_wh * 1.0, 1)
        })
    end
  end

  # The car's power, nil when neither its current nor the charger's power
  # is known
  defp live_w(%{actual_a: amps} = input) when is_number(amps), do: car_w(input) * 1.0
  defp live_w(%{car_w: watts} = input) when is_number(watts), do: car_w(input) * 1.0
  defp live_w(_input), do: nil

  # The window the schedule has now, or nil (also when it is ignored)
  defp active_window(%{schedule: %{follow: true, windows: windows}, now: now}) do
    Enum.find(windows, fn window ->
      DateTime.compare(window.from, now) != :gt and DateTime.compare(now, window.until) == :lt
    end)
  end

  defp active_window(_input), do: nil

  # The energy the car took in the current window, from the charger's power
  # between cycles (a gap of more than a minute isn't guessed)
  defp track_energy(state, input, nil = _window, _charging?),
    do: %{state | window: nil, last_at: input.now}

  defp track_energy(state, input, window, charging?) do
    current =
      case state.window do
        %{from: from} = current -> if from == window.from, do: current
        nil -> nil
      end || %{from: window.from, delivered_wh: 0.0}

    seconds = if state.last_at, do: DateTime.diff(input.now, state.last_at, :millisecond) / 1000

    added =
      if charging? and is_number(seconds) and seconds > 0 and seconds <= 60,
        do: car_w(input) * seconds / 3600,
        else: 0.0

    %{state | window: %{current | delivered_wh: current.delivered_wh + added}, last_at: input.now}
  end

  defp delivered_wh(%{window: %{from: from, delivered_wh: wh}}, %{from: from}), do: wh
  defp delivered_wh(_state, _window), do: 0.0

  defp energy_reached?(state, window),
    do: delivered_wh(state, window) >= window.energy_wh

  # A session starts when the box starts it (see start?) or when the car
  # charges without one (started by hand, or by the car when plugged in);
  # it ends when the car isn't charging any more, except the box's own
  # session in a window that still wants charging: a car stopped in the app
  # isn't started again
  defp track_session(%{session: nil} = state, input, _window, true = _charging?, _plugged?),
    do: %{state | session: %{by_box: false, limit_a: input.setpoint_a || input.max_a}}

  defp track_session(%{session: %{by_box: true}} = state, input, window, false, plugged?) do
    keep? = plugged? and input.status != "complete" and wants_charging?(state, window)
    if keep?, do: state, else: %{state | session: nil}
  end

  defp track_session(%{session: %{}} = state, _input, _window, false, _plugged?),
    do: %{state | session: nil}

  defp track_session(state, _input, _window, _charging?, _plugged?), do: state

  # Unplugged: whatever the box stopped before is forgotten
  defp forget_stop(state, false = _plugged?), do: %{state | stopped_by_box: false}
  defp forget_stop(state, _plugged?), do: state

  defp wants_charging?(_state, nil), do: false
  defp wants_charging?(state, window), do: not energy_reached?(state, window)

  defp start?(state, input, window, charging?, plugged?) do
    startable? =
      input.has_switch and plugged? and not charging? and input.status != "complete" and
        is_nil(state.session) and settled?(state, input.now)

    startable? and
      case input.schedule do
        %{follow: true} -> wants_charging?(state, window)
        # Undo the box's own stop once the schedule is ignored
        %{follow: false} -> state.stopped_by_box
        nil -> false
      end
  end

  defp stop_reason(state, %{schedule: %{follow: true}} = input, window, true = _charging?) do
    if input.has_switch and settled?(state, input.now, :stop) do
      cond do
        window && energy_reached?(state, window) -> "energy_reached"
        window -> nil
        match?(%{by_box: true}, state.session) -> "window_ended"
        true -> "outside_schedule"
      end
    end
  end

  defp stop_reason(_state, _input, _window, _charging?), do: nil

  defp settled?(state, now, command \\ :start)

  defp settled?(%{last_command_at: nil}, _now, _command), do: true

  defp settled?(%{last_command_at: at, last_command: last}, now, command) do
    wait = if last == :stop and command == :stop, do: @stop_again_s, else: @settle_s
    DateTime.diff(now, at) >= wait
  end

  # The current the session wants before the cap: the plan's when it plans
  # charging now; with the schedule ignored, what the session started with
  defp wanted_a(state, input) do
    case {input.schedule, state.session} do
      {%{follow: true}, _session} -> plan_a(input)
      {_schedule, %{by_box: false, limit_a: limit}} when is_number(limit) -> clamp(limit, input)
      _ -> plan_a(input)
    end
  end

  defp plan_a(%{plan: %{"mode" => "charge", "max_current_a" => amps}} = input)
       when is_number(amps),
       do: clamp(amps, input)

  defp plan_a(input), do: input.max_a

  defp adjust_current(state, input) do
    amps = clamp(min(wanted_a(state, input), budget_a(input)), input)

    write? =
      is_number(input.setpoint_a) and abs(amps - input.setpoint_a) >= 1 and
        (is_nil(state.last_write_at) or
           DateTime.diff(input.now, state.last_write_at) >= @write_every_s)

    if write?,
      do: {%{state | last_write_at: input.now}, [{:set_current, amps}]},
      else: {state, []}
  end

  # The current that keeps the rest of the quarter hour under the cap,
  # given what the house draws without the car
  defp budget_a(%{cap_w: cap} = input) when is_number(cap) do
    limit_wh = OpgewektAgent.Control.Budget.limit_wh(cap)

    # What the rest of the quarter hour allows, but never more than the cap
    # itself: room left over in the quarter (because the battery covered
    # its start) isn't for the car
    allowed_w =
      if input.remaining_h > 0.002,
        do: min((limit_wh - input.used_wh) / input.remaining_h, limit_wh * 4),
        else: limit_wh * 4

    house_w = (input.grid_w || 0) - car_w(input)
    floor((allowed_w - house_w) / (@volts * input.phases))
  end

  defp budget_a(input), do: input.max_a

  # The car's power: from its current (in amps, finer than chargers that
  # report power in whole kW), else the charger's power, else nothing
  defp car_w(%{actual_a: amps, phases: phases}) when is_number(amps),
    do: max(amps, 0) * @volts * phases

  defp car_w(%{car_w: watts}) when is_number(watts), do: max(watts, 0)

  defp car_w(_input), do: 0

  defp clamp(amps, input), do: amps |> max(input.min_a) |> min(input.max_a) |> round()
end
