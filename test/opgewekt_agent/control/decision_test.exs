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

  test "sells at the planned power, down to the slot's target charge" do
    sell =
      slot(%{
        "soc_target_pct" => 40.0,
        "max_discharge_w" => 5_000.0,
        "discharge_w" => 5_000.0
      })

    modes = ["discharge" | @modes]

    assert %{mode: "discharge", reason: "plan"} =
             decision = Decision.decide(input(slot: sell, soc: 60.0, modes: modes))

    assert Decision.discharge_power_w(decision, input(slot: sell)) == 5_000

    # At the target: the battery covers the house only
    assert %{mode: "normal"} = Decision.decide(input(slot: sell, soc: 40.0, modes: modes))

    # The minimum charge stops selling
    assert %{mode: "hold_discharge", reason: "min_soc"} =
             Decision.decide(
               input(
                 slot: put_in(sell, ["battery", "soc_target_pct"], 5.0),
                 soc: 10.0,
                 modes: modes
               )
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

  describe "charging to a grid target" do
    defp charge,
      do: slot(%{"allow_grid_charge" => true, "soc_target_pct" => 90.0, "max_discharge_w" => 0.0})

    test "charges next to a house that a fixed charge wouldn't fit beside" do
      # House 1.5 kW: a fixed 2.6 kW charge would make 4.1 kW, over the cap
      busy = [slot: charge(), idle_grid_w: 1_500.0]
      assert %{mode: "hold_discharge", reason: "peak_guard"} = Decision.decide(input(busy))

      assert %{mode: "charge", reason: "plan"} =
               Decision.decide(input(busy ++ [grid_target: true]))
    end

    test "the target is the room left in the quarter hour, never more than the cap" do
      # 4 kW cap: 960 Wh per quarter hour, 3840 W
      assert Decision.charge_target_w(input([])) == 3_840.0
      # Half the quarter left, 600 Wh used: 360 Wh in 0.125 h
      assert Decision.charge_target_w(input(used_wh: 600.0, remaining_h: 0.125)) == 2_880.0
      # Little imported so far: still no more than the cap
      assert Decision.charge_target_w(input(used_wh: 0.0, remaining_h: 0.1)) == 3_840.0
      assert Decision.charge_target_w(input(used_wh: 1_000.0)) == 0
    end

    test "steps down when the target leaves the battery nothing: the car takes the room" do
      # House and car 3.7 kW under a 3.84 kW target: less than 200 W left
      car = [slot: charge(), idle_grid_w: 3_700.0, grid_target: true]
      assert %{mode: "hold_discharge", reason: "peak_guard"} = Decision.decide(input(car))
    end
  end
end
