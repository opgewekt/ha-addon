defmodule OpgewektAgent.Control.SunnyBoy do
  @moduledoc """
  Direct power control for Sunny Boy Smart Energy without an SMA grid meter.
  P1 import and measured battery charge are positive. SMA's signed setpoint
  is the opposite: positive discharges. Zero explicitly idles the battery.
  """
  alias OpgewektAgent.Control.Decision

  @modes ~w(normal hold_charge hold_discharge charge discharge)
  @deadband_w 50
  @import_margin_w 75
  @settle_ms 6_000
  @tracking_ms 15_000
  @wake_ms 120_000
  @ramp_ms 60_000
  @progress_w 50
  @cooldown_ms 120_000

  def enabled?(%{"adapter" => "sma_sbse"}), do: true
  def enabled?(_), do: false

  # Do not let a mixed set of scripts or AC inverter power drive the loop.
  def configured?(asset) do
    entities = asset["entities"] || %{}
    specs = asset["specs"] || %{}

    Enum.all?(@modes, fn mode ->
      get_in(entities, ["mode_" <> mode, "entity_id"]) == "script.opgewekt_sbse_" <> mode
    end) and is_nil(entities["power"]) and
      Enum.all?(~w(power_charge power_discharge soc), fn key ->
        match?(%{"entity_id" => id, "direction" => "read"} when is_binary(id), entities[key])
      end) and
      Enum.all?(~w(max_charge_w max_discharge_w), fn key ->
        is_number(specs[key]) and specs[key] > 0
      end)
  end

  def floor_pct(specs), do: max(10, specs["min_soc_pct_hw"] || 0)

  # The wake clock belongs to an idle-to-active transition, not to the
  # latest write. Keepalives and smaller targets must not buy more time.
  def cycle(asset, input, readings, feedback, startup) do
    %{now: now, previous: previous} = feedback
    phase = advance(startup, feedback, readings)
    decision = decide(asset, input, readings, Map.put(feedback, :phase, phase))

    cond do
      decision.mode in ["charge", "discharge"] ->
        {decision, nil}

      match?({:cooldown, _}, phase) ->
        reason = if decision.edge_mode == :safe_stop, do: decision.reason, else: "wake_cooldown"
        {%{decision | setpoint_w: 0, reason: reason}, phase}

      decision.setpoint_w == 0 ->
        {decision, nil}

      readings.battery_w == 0 and previous in [nil, 0] ->
        {decision, {:waiting, now}}

      true ->
        {decision, phase}
    end
  end

  defp advance(
         {:waiting, since},
         %{now: now, previous: previous},
         %{battery_w: battery} = readings
       ) do
    elapsed = DateTime.diff(now, since, :millisecond)

    cond do
      not is_number(battery) or previous in [nil, 0] ->
        nil

      elapsed < 0 or elapsed > @wake_ms ->
        {:cooldown, now}

      battery != 0 and (previous * battery > 0 or not newer?(readings.battery_at, since)) ->
        {:cooldown, now}

      battery != 0 and elapsed < @settle_ms ->
        # A response during normal settling is not a cold start.
        track(previous, battery, since, now)

      battery != 0 ->
        if off_target?(previous, battery) do
          {:ramping,
           %{started: now, progress: now, reference_w: battery, sample: readings.battery_at}}
        end

      elapsed == @wake_ms ->
        {:cooldown, now}

      true ->
        {:waiting, since}
    end
  end

  defp advance({:ramping, ramp}, %{previous: previous, now: now}, %{
         battery_w: battery,
         battery_at: at
       })
       when is_number(battery) do
    elapsed = DateTime.diff(now, ramp.started, :millisecond)
    stalled = DateTime.diff(now, ramp.progress, :millisecond)
    fresh? = newer?(at, ramp.sample)
    next = if fresh?, do: %{ramp | sample: at}, else: ramp

    cond do
      previous * battery > 0 or elapsed < 0 or stalled < 0 or
        elapsed > @ramp_ms or stalled > @tracking_ms ->
        {:cooldown, now}

      fresh? and battery != 0 and not off_target?(previous, battery) ->
        nil

      elapsed >= @ramp_ms ->
        {:cooldown, now}

      fresh? and progressing?(previous, ramp.reference_w, battery) ->
        {:ramping, %{next | progress: now, reference_w: battery}}

      stalled >= @tracking_ms ->
        {:cooldown, now}

      true ->
        {:ramping, next}
    end
  end

  defp advance({:tracking, since}, %{previous: previous, now: now}, %{battery_w: battery})
       when is_number(battery),
       do: track(previous, battery, since, now)

  defp advance({:cooldown, since}, %{now: now, previous: previous}, _) do
    if previous not in [nil, 0] or DateTime.diff(now, since, :millisecond) < @cooldown_ms,
      do: {:cooldown, since}
  end

  defp advance(_, _, _), do: nil

  defp track(previous, battery, since, now) do
    cond do
      previous * battery > 0 -> {:cooldown, now}
      battery != 0 and not off_target?(previous, battery) -> nil
      DateTime.diff(now, since, :millisecond) >= @tracking_ms -> :untracked
      true -> {:tracking, since}
    end
  end

  # Compare both measurements against the same target. Reducing the
  # setpoint cannot manufacture progress, nor can oscillating around a
  # previously reached power level.
  defp progressing?(target, reference, battery) do
    abs(battery) > abs(reference) and
      abs(target + reference) - abs(target + battery) >= @progress_w
  end

  defp off_target?(previous, battery),
    do: abs(previous + battery) > max(150, abs(previous) * 0.2)

  def decide(asset, input, readings, feedback) do
    %{soc: soc, grid_w: grid, battery_w: battery} = readings

    if is_number(grid) and is_number(battery) and
         is_number(soc) and soc >= 0 and soc <= 100 and is_number(input.min_soc) and
         is_number(input.cap_w) and input.cap_w > 0 do
      # Don't feed the previous battery action back as household load.
      idle = grid - battery
      specs = asset["specs"]
      floor = max(input.min_soc, floor_pct(specs))
      slot = get_in(input, [:slot, "battery"]) || %{}
      target = slot["soc_target_pct"]
      charge = limit(specs["max_charge_w"], slot["max_charge_w"])
      discharge = limit(specs["max_discharge_w"], slot["max_discharge_w"])
      # Leave room for conversion losses, and react immediately to rising load.
      room = max(0, Decision.charge_target_w(input) - max(input.idle_grid_w, idle))
      charge = if soc >= 98, do: 0, else: min(charge, room * 0.95)
      discharge = if soc <= floor, do: 0, else: discharge

      balance = balance(idle, readings, feedback)

      {mode, watts, reason} =
        cond do
          slot["allow_grid_charge"] == true and (not is_number(target) or soc < target) and
              soc < 98 ->
            if charge >= 200,
              do: {"charge", -charge, "plan"},
              else: {"hold_discharge", 0, "peak_guard"}

          is_number(slot["discharge_w"]) and slot["discharge_w"] > 0 and discharge > 0 and
              (not is_number(target) or soc > target) ->
            {"discharge", min(discharge, slot["discharge_w"]), "plan"}

          discharge == 0 ->
            {"hold_discharge", min(balance, 0), if(soc <= floor, do: "min_soc", else: "plan")}

          charge == 0 ->
            {"hold_charge", max(balance, 0), "plan"}

          true ->
            {"normal", balance, "plan"}
        end

      watts = watts |> max(-charge) |> min(discharge) |> trunc()

      %{
        mode: mode,
        setpoint_w: if(abs(watts) < @deadband_w, do: 0, else: watts),
        reason: if(input.slot, do: reason, else: "no_plan"),
        edge_mode: if(input.slot, do: :following_plan, else: :fallback)
      }
    else
      %{mode: "normal", setpoint_w: 0, edge_mode: :safe_stop, reason: "readings_missing"}
    end
  end

  # Self-consumption only. Leave some load on the grid, but don't
  # intentionally import to charge. Planned sales and grid charging have
  # their own targets. All branches still pass through the limits above.
  defp balance(idle, readings, feedback) do
    target = if idle > 0, do: max(0, idle - @import_margin_w), else: idle
    %{previous: previous, written_at: written, now: now} = feedback
    %{grid_w: grid, battery_w: battery, grid_at: grid_at, battery_at: battery_at} = readings

    cond do
      is_nil(previous) or is_nil(written) ->
        target

      # Never carry a scheduled sale or grid charge into self-consumption.
      feedback.mode in ["charge", "discharge"] and previous != 0 ->
        0

      feedback[:phase] == :untracked ->
        0

      # A new P1 export takes priority over settling. Never subtract the
      # same export twice, or reverse straight into forced charging.
      previous > 0 and grid < 0 and newer?(grid_at, written) ->
        max(0, min(target, previous + grid - @import_margin_w))

      # Until the first response tracks, allow reductions even during
      # settling but never reverse or chase an increasing target.
      match?({phase, _} when phase in [:waiting, :ramping, :tracking], feedback[:phase]) ->
        if previous > 0, do: max(0, min(previous, target)), else: min(0, max(previous, target))

      # A delayed meter or SMA sample can otherwise echo our own step
      # back as new load. On a missed response don't keep driving blind.
      DateTime.diff(now, written, :millisecond) < @settle_ms ->
        previous

      not newer?(grid_at, written) or
          (previous != 0 and
             (not newer?(battery_at, written) or
                off_target?(previous, battery))) ->
        if DateTime.diff(now, written, :millisecond) < @tracking_ms, do: previous, else: 0

      previous * target < 0 or (previous == 0 and battery != 0) ->
        0

      abs(target - previous) < @deadband_w and abs(target) >= @deadband_w ->
        previous

      true ->
        target
    end
  end

  defp newer?(nil, _), do: false
  defp newer?(at, written), do: DateTime.after?(at, written)

  defp limit(maximum, planned) when is_number(planned), do: min(maximum, max(0, planned))
  defp limit(maximum, _), do: maximum
end
