defmodule OpgewektAgent.Control.DecisionTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Control.Decision

  @modes ~w(normal hold_discharge charge hold_charge)

  defp input(overrides) do
    Map.merge(
      %{
        readings_ok: true,
        slot: %{
          "battery" => %{
            "soc_target_pct" => 80.0,
            "allow_grid_charge" => false,
            "max_discharge_w" => 8000.0
          }
        },
        soc: 50.0,
        min_soc: 10,
        cap_w: 4_000,
        used_wh: 0.0,
        remaining_h: 0.25,
        idle_grid_w: 1_200.0,
        charge_w: 2_600,
        modes: @modes
      },
      Map.new(overrides)
    )
  end

  defp slot(battery), do: %{"battery" => battery}

  test "follows the plan: charge, hold or normal" do
    charge =
      slot(%{"allow_grid_charge" => true, "soc_target_pct" => 90.0, "max_discharge_w" => 0.0})

    assert %{mode: "charge", edge_mode: :following_plan, reason: "plan"} =
             Decision.decide(input(slot: charge))

    # At the target the battery holds instead
    assert %{mode: "hold_discharge"} = Decision.decide(input(slot: charge, soc: 90.0))

    hold = slot(%{"allow_grid_charge" => false, "max_discharge_w" => 0.0})
    assert %{mode: "hold_discharge", reason: "plan"} = Decision.decide(input(slot: hold))

    assert %{mode: "normal", reason: "plan"} = Decision.decide(input([]))
  end

  test "a partial discharge holds the battery and lets the peak guard release it" do
    # House and car 4.65 kW; the plan wants the battery to deliver 650 W
    partial = slot(%{"max_discharge_w" => 650.0})

    assert %{mode: "hold_discharge", reason: "plan_partial"} =
             Decision.decide(input(slot: partial, idle_grid_w: 3_800.0))

    # The quarter hour can't take 4.65 kW for the rest of it: released
    assert %{mode: "normal", reason: "peak_guard"} =
             Decision.decide(input(slot: partial, idle_grid_w: 4_650.0))

    # Late in the quarter it fits again: back to hold
    assert %{mode: "hold_discharge"} =
             Decision.decide(
               input(slot: partial, idle_grid_w: 4_650.0, used_wh: 700.0, remaining_h: 0.05)
             )

    # The plan wants (about) all the house takes: plain normal
    assert %{mode: "normal", reason: "plan"} =
             Decision.decide(
               input(slot: slot(%{"max_discharge_w" => 1_500.0}), idle_grid_w: 1_600.0)
             )
  end

  test "no plan or missing readings: normal" do
    assert %{mode: "normal", edge_mode: :fallback, reason: "no_plan"} =
             Decision.decide(input(slot: nil))

    assert %{mode: "normal", edge_mode: :safe_stop, reason: "readings_missing"} =
             Decision.decide(input(readings_ok: false))
  end

  test "the peak guard steps charging down when the quarter hour would go over the cap" do
    charge =
      slot(%{"allow_grid_charge" => true, "soc_target_pct" => 90.0, "max_discharge_w" => 0.0})

    # 1.2 kW house + 2.6 kW charging = 3.8 kW: fits under 4 kW
    assert %{mode: "charge"} = Decision.decide(input(slot: charge))

    # The dryer: 3 kW house + charging doesn't fit; holding (3 kW) does
    assert %{mode: "hold_discharge", reason: "peak_guard"} =
             Decision.decide(input(slot: charge, idle_grid_w: 3_000.0))

    # Cooking on top: 5 kW doesn't fit either; the battery covers the house
    assert %{mode: "normal", reason: "peak_guard"} =
             Decision.decide(input(slot: charge, idle_grid_w: 5_000.0))

    # Late in a quarter hour that already used most of its budget
    assert %{mode: "normal", reason: "peak_guard"} =
             Decision.decide(
               input(slot: slot(%{"max_discharge_w" => 0.0}), used_wh: 920.0, remaining_h: 0.05)
             )
  end

  test "the minimum charge wins over the peak guard" do
    hold = slot(%{"max_discharge_w" => 8000.0})

    assert %{mode: "hold_discharge", reason: "min_soc"} =
             Decision.decide(input(slot: hold, soc: 10.0))

    # Even when the house would push the quarter hour over the cap
    assert %{mode: "hold_discharge"} =
             Decision.decide(input(slot: hold, soc: 9.0, idle_grid_w: 6_000.0))
  end

  test "an unmapped mode falls back" do
    charge =
      slot(%{"allow_grid_charge" => true, "soc_target_pct" => 90.0, "max_discharge_w" => 0.0})

    assert %{mode: "hold_discharge", reason: "unsupported"} =
             Decision.decide(input(slot: charge, modes: ~w(normal hold_discharge)))

    assert %{mode: "normal", reason: "unsupported"} =
             Decision.decide(input(slot: charge, modes: ~w(normal)))
  end
end
