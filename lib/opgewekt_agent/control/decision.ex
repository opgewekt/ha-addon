defmodule OpgewektAgent.Control.Decision do
  @moduledoc """
  Which mode the battery should be in, every control cycle (brief section
  13.5). Pure.

  In order:

  1. **safe_stop**: grid power or the battery's charge missing for a while:
     `normal`, the inverter decides.
  2. **fallback**: no plan slot for now (no plan, expired): `normal`.
  3. **following_plan**: the slot's battery targets give the wanted mode:
     grid charging allowed and under the slot's target charge: `charge`;
     selling (`discharge_w`) and above the slot's target charge:
     `discharge`, at that power (`power_w` for the script);
     no discharging planned (`max_discharge_w` 0): `hold_discharge`;
     less discharging planned than the house would take in `normal`
     (where the inverter covers everything): `hold_discharge`, and the
     peak guard below releases the battery just long enough per quarter
     hour to stay under the cap, which averages to the planned
     discharge; else `normal`.
  4. **Minimum charge** (`min_soc_pct`): at or under it, a discharging mode
     becomes `hold_discharge`, whatever else happens.
  5. **Peak guard** (`max_grid_import_w`): the capacity tariff bills the
     quarter-hour average. When the quarter hour's import so far plus the
     mode's import for the rest of it would go over the cap, the mode steps
     down: `charge` → `hold_discharge` → `normal` (where the battery covers
     the house). Not below what the minimum charge allows.
  6. Modes the battery doesn't have fall back: `charge` → `hold_discharge` →
     `normal`, `discharge` → `hold_charge` → `normal`.

  **Charging to a grid target** (`:grid_target`, a battery whose `charge`
  mode holds the grid import at a target, such as SMA's `GridWSpt`): the
  box sets the target to what the rest of the quarter hour allows under the
  cap (`charge_target_w/1`); the house and the car go first and the
  battery takes the rest. Such a `charge` fits as long as that leaves the
  battery at least 200 W; otherwise it steps down like a fixed `charge`.

  Input map:

    * `:readings_ok` - grid power and charge are current
    * `:slot` - the plan slot for now, or nil
    * `:soc`, `:min_soc` - state of charge and its minimum (%)
    * `:cap_w` - `max_grid_import_w`
    * `:used_wh`, `:remaining_h` - the quarter hour so far (`Budget`)
    * `:idle_grid_w` - what the grid would carry with the battery idle
      (grid power minus battery power)
    * `:charge_w` - grid charging power of the `charge` mode
    * `:modes` - the battery's mapped modes (with `"normal"`)
    * `:grid_target` - whether `charge` holds a grid target (optional)

  Returns `%{mode:, edge_mode:, reason:}`; `reason` explains the mode
  (`plan`, `no_plan`, `readings_missing`, `min_soc`, `peak_guard`,
  `unsupported`).
  """

  alias OpgewektAgent.Control.Budget

  # Normal must deliver this much more than planned before the box holds
  # the battery and lets the peak guard release it per quarter hour
  @partial_margin_w 300

  @fallbacks %{
    "charge" => ["hold_discharge", "normal"],
    "discharge" => ["hold_charge", "normal"],
    "hold_discharge" => ["normal"],
    "hold_charge" => ["normal"],
    "normal" => []
  }

  @spec decide(map()) :: %{mode: String.t(), edge_mode: atom(), reason: String.t()}
  def decide(%{readings_ok: false}),
    do: %{mode: "normal", edge_mode: :safe_stop, reason: "readings_missing"}

  def decide(%{slot: nil}), do: %{mode: "normal", edge_mode: :fallback, reason: "no_plan"}

  def decide(input) do
    {wanted, reason} = wanted(input)
    {wanted, reason} = min_soc(wanted, reason, input)
    {mode, reason} = peak_guard(wanted, reason, input)
    {mode, reason} = supported(mode, reason, input)
    %{mode: mode, edge_mode: :following_plan, reason: reason}
  end

  defp wanted(%{slot: slot, soc: soc} = input) do
    battery = slot["battery"] || %{}
    target = battery["soc_target_pct"]

    cond do
      battery["allow_grid_charge"] == true and (not is_number(target) or soc < target) ->
        {"charge", "plan"}

      # Selling: down to the slot's target charge, then the house only
      selling?(battery) and (not is_number(target) or soc > target) ->
        {"discharge", "plan"}

      battery["max_discharge_w"] == 0 or battery["max_discharge_w"] == 0.0 ->
        {"hold_discharge", "plan"}

      # Partial discharge (e.g. covering only what the car pushes over the
      # cap): normal would empty the battery into the whole house
      is_number(battery["max_discharge_w"]) and
          max(input.idle_grid_w, 0) - battery["max_discharge_w"] > @partial_margin_w ->
        {"hold_discharge", "plan_partial"}

      true ->
        {"normal", "plan"}
    end
  end

  defp selling?(battery), do: is_number(battery["discharge_w"]) and battery["discharge_w"] > 0

  @doc """
  The power to discharge at when selling (the slot's `discharge_w`, W), for
  the `discharge` mode's script; nil for other modes.
  """
  @spec discharge_power_w(map(), map()) :: integer() | nil
  def discharge_power_w(%{mode: "discharge"}, %{slot: %{"battery" => battery}})
      when is_map(battery) do
    if selling?(battery), do: round(battery["discharge_w"])
  end

  def discharge_power_w(_decision, _input), do: nil

  # At the minimum charge the battery may not discharge further
  defp min_soc(mode, reason, %{soc: soc, min_soc: min}) when mode in ["normal", "discharge"] do
    if is_number(min) and soc <= min, do: {"hold_discharge", "min_soc"}, else: {mode, reason}
  end

  defp min_soc(mode, reason, _input), do: {mode, reason}

  defp peak_guard(mode, reason, %{cap_w: cap} = input) when is_number(cap) do
    limit = Budget.limit_wh(cap)
    floor = if reason == "min_soc", do: "hold_discharge", else: "normal"
    candidates = [mode | Map.get(@fallbacks, mode, [])] |> take_until(floor)

    case Enum.find(candidates, &fits?(&1, input, limit)) do
      ^mode -> {mode, reason}
      nil -> {List.last(candidates), "peak_guard"}
      other -> {other, "peak_guard"}
    end
  end

  defp peak_guard(mode, reason, _input), do: {mode, reason}

  defp take_until(modes, floor) do
    {before, rest} = Enum.split_while(modes, &(&1 != floor))
    before ++ Enum.take(rest, 1)
  end

  @min_target_charge_w 200

  @doc """
  The grid import the rest of the quarter hour allows under the cap, in W:
  the target for a battery that charges to a grid target. Never more than
  the cap itself (with its margin): room left over earlier in the quarter
  isn't spent at once.
  """
  @spec charge_target_w(map()) :: number()
  def charge_target_w(%{cap_w: cap} = input) when is_number(cap) do
    limit = Budget.limit_wh(cap)

    if input.remaining_h > 0.002,
      do: max(min((limit - input.used_wh) / input.remaining_h, limit * 4), 0),
      else: limit * 4
  end

  def charge_target_w(_input), do: 0

  # Whether the quarter hour stays under the cap if the rest of it is in
  # this mode. In normal the inverter keeps the grid near zero. A charge to
  # a grid target stays under it by construction; it fits while the target
  # leaves the battery something to charge
  defp fits?("charge", %{grid_target: true} = input, _limit),
    do: charge_target_w(input) >= max(input.idle_grid_w, 0) + @min_target_charge_w

  defp fits?(mode, input, limit),
    do: input.used_wh + grid_w(mode, input) * input.remaining_h <= limit

  defp grid_w("charge", input), do: max(input.idle_grid_w, 0) + input.charge_w
  defp grid_w("normal", _input), do: 0
  defp grid_w("discharge", _input), do: 0
  defp grid_w(_hold, input), do: max(input.idle_grid_w, 0)

  defp supported(mode, reason, %{modes: modes}) do
    if mode in modes do
      {mode, reason}
    else
      fallback = Enum.find(Map.fetch!(@fallbacks, mode), &(&1 in modes)) || "normal"
      {fallback, if(reason == "plan", do: "unsupported", else: reason)}
    end
  end
end
