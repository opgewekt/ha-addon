defmodule OpgewektAgent.Control.Ev do
  @moduledoc """
  The car's charging, every control cycle (brief sections 13.5 and 13.6).
  Pure: returns the new state and the actions to take.

  The rule is: no stop-and-go. A session starts once and stops once per
  charging window; in between only the current changes.

    * **Start** when the plan wants the car to charge, the car is plugged in
      and not charging, the box has no session yet and its last stop is at
      least 30 minutes ago. First the current is set, then the switch.
    * **Stop** only a session the box started, when the plan has no
      charging for now and the next half hour.
    * **Current** while charging: the plan's current (or, for a session
      someone started by hand, the current it had then), lowered so the
      quarter hour stays under the grid cap, never below the minimum (the
      battery covers what is left). Written when it differs by at least
      1 A, at most once a minute.
    * A session someone started by hand is never stopped.

  Actions: `{:set_current, amps}`, `:start`, `:stop`.
  """

  @volts 230
  @write_every_s 60
  @restart_after_s 30 * 60
  @charging ~w(charging starting)
  @unplugged [nil, "disconnected", "unavailable", "unknown"]

  defstruct session: nil, last_stop_at: nil, last_write_at: nil

  @type t :: %__MODULE__{}

  @doc """
  Input map:

    * `:now`
    * `:status` - the charger's status (`charging`, `stopped`, `complete`,
      `disconnected`, ...)
    * `:setpoint_a` - the current limit now set; `:actual_a` - the current
      the car draws per phase (nil if unknown)
    * `:plan` - the plan's `ev` targets for now (`%{"mode" => "charge",
      "max_current_a" => 16}`) or nil; `:upcoming` - those of the next two
      quarter hours
    * `:min_a`, `:max_a`, `:phases` - the charger's specs
    * `:has_switch` - whether `charge_switch` is mapped
    * `:cap_w`, `:used_wh`, `:remaining_h` - the quarter hour's budget
    * `:grid_w` - grid power now
  """
  @spec decide(t(), map()) :: {t(), [term()]}
  def decide(%__MODULE__{} = state, input) do
    charging? = input.status in @charging
    plugged? = input.status not in @unplugged

    state = track_session(state, input, charging?, plugged?)

    cond do
      start?(state, input, charging?, plugged?) ->
        amps = clamp(min(plan_a(input), budget_a(input)), input)

        {%{state | session: %{by_box: true, limit_a: plan_a(input)}, last_write_at: input.now},
         [{:set_current, amps}, :start]}

      stop?(state, input, charging?) ->
        {%{state | session: nil, last_stop_at: input.now}, [:stop]}

      charging? ->
        adjust_current(state, input)

      true ->
        {state, []}
    end
  end

  # A session starts when the box starts it (see start?) or when the car
  # charges without one (started by hand); it ends when the car isn't
  # charging any more and the box won't wait for it
  defp track_session(%{session: nil} = state, input, true = _charging?, _plugged?),
    do: %{state | session: %{by_box: false, limit_a: input.setpoint_a || input.max_a}}

  defp track_session(%{session: %{by_box: false}} = state, _input, false, _plugged?),
    do: %{state | session: nil}

  # The box's own session ends when the car is done, unplugged, or the plan
  # no longer wants charging (a car stopped in the app isn't restarted)
  defp track_session(%{session: %{by_box: true}} = state, input, false, plugged?) do
    if not plugged? or input.status == "complete" or not plan_on?(input.plan),
      do: %{state | session: nil},
      else: state
  end

  defp track_session(state, _input, _charging?, _plugged?), do: state

  defp start?(state, input, charging?, plugged?) do
    input.has_switch and plugged? and not charging? and input.status != "complete" and
      is_nil(state.session) and plan_on?(input.plan) and restart_allowed?(state, input.now)
  end

  defp stop?(%{session: %{by_box: true}}, input, true = _charging?) do
    input.has_switch and not plan_on?(input.plan) and not Enum.any?(input.upcoming, &plan_on?/1)
  end

  defp stop?(_state, _input, _charging?), do: false

  defp restart_allowed?(%{last_stop_at: nil}, _now), do: true
  defp restart_allowed?(%{last_stop_at: at}, now), do: DateTime.diff(now, at) >= @restart_after_s

  defp plan_on?(%{"mode" => "charge"}), do: true
  defp plan_on?(_plan), do: false

  defp plan_a(%{plan: %{"max_current_a" => amps}} = input) when is_number(amps),
    do: clamp(amps, input)

  defp plan_a(input), do: input.max_a

  defp adjust_current(state, input) do
    wanted =
      case state.session do
        %{by_box: true} -> plan_a(input)
        %{limit_a: limit} when is_number(limit) -> limit
        _ -> input.max_a
      end

    amps = clamp(min(wanted, budget_a(input)), input)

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

  defp car_w(%{actual_a: amps, phases: phases}) when is_number(amps), do: amps * @volts * phases
  defp car_w(_input), do: 0

  defp clamp(amps, input), do: amps |> max(input.min_a) |> min(input.max_a) |> round()
end
