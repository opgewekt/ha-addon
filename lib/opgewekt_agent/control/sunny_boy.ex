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

      # A new P1 export takes priority over settling. Never subtract the
      # same export twice, or reverse straight into forced charging.
      previous > 0 and grid < 0 and newer?(grid_at, written) ->
        max(0, min(target, previous + grid - @import_margin_w))

      # A delayed meter or SMA sample can otherwise echo our own step
      # back as new load. On a missed response don't keep driving blind.
      DateTime.diff(now, written, :millisecond) < @settle_ms ->
        previous

      not newer?(grid_at, written) or
          (previous != 0 and
             (not newer?(battery_at, written) or
                abs(previous + battery) > max(150, abs(previous) * 0.2))) ->
        if DateTime.diff(now, written) < 15, do: previous, else: 0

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
