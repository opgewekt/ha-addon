defmodule OpgewektAgent.Control.EvTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Control.Ev

  @t0 ~U[2026-11-28 23:00:00Z]

  defp input(overrides) do
    Map.merge(
      %{
        now: @t0,
        status: "stopped",
        setpoint_a: 16.0,
        actual_a: nil,
        plan: %{"mode" => "charge", "max_current_a" => 16.0},
        upcoming: [%{"mode" => "charge"}, %{"mode" => "charge"}],
        min_a: 5,
        max_a: 16,
        phases: 3,
        has_switch: true,
        cap_w: 4_000,
        used_wh: 0.0,
        remaining_h: 0.25,
        grid_w: 1_200
      },
      Map.new(overrides)
    )
  end

  test "starts once, at a current that fits under the cap, then only adjusts the current" do
    # House 1.2 kW, 4 kW cap: (3840 - 1200) / 690 = 3 A, so the minimum
    {ev, actions} = Ev.decide(%Ev{}, input([]))
    assert actions == [{:set_current, 5}, :start]

    # Starting takes a while: no second start
    assert {ev, []} = Ev.decide(ev, input(now: DateTime.add(@t0, 10), setpoint_a: 5.0))

    # Charging at 5 A: nothing to change
    charging = [status: "charging", setpoint_a: 5.0, actual_a: 5.0, grid_w: 4_650]
    assert {ev, []} = Ev.decide(ev, input([now: DateTime.add(@t0, 70)] ++ charging))

    # The battery covers part of the house: room for more current
    {ev, actions} = Ev.decide(ev, input(charging ++ [now: DateTime.add(@t0, 140), grid_w: 2_900]))
    assert actions == [{:set_current, 6}]

    # Never twice within a minute
    assert {_ev, []} =
             Ev.decide(ev, input(charging ++ [now: DateTime.add(@t0, 160), grid_w: 2_000]))
  end

  test "a peak lowers the current to the minimum, but never stops the session" do
    ev = %Ev{session: %{by_box: true, limit_a: 16}}
    peak = [status: "charging", setpoint_a: 10.0, actual_a: 10.0, grid_w: 9_000, used_wh: 900.0]
    assert {_ev, [{:set_current, 5}]} = Ev.decide(ev, input(peak))
  end

  test "stops a box session once the plan has no charging for the next half hour" do
    ev = %Ev{session: %{by_box: true, limit_a: 16}}
    charging = [status: "charging", setpoint_a: 16.0, actual_a: 16.0, grid_w: 12_000]

    # Plan off now, but charging again within the half hour: keep going
    assert {_ev, actions} = Ev.decide(ev, input([plan: nil] ++ charging))
    refute :stop in actions

    assert {ev, [:stop]} = Ev.decide(ev, input([plan: nil, upcoming: [nil, nil]] ++ charging))

    # No new start within 30 minutes, then one start
    back = [status: "stopped", plan: %{"mode" => "charge"}]
    assert {_ev, []} = Ev.decide(ev, input([now: DateTime.add(@t0, 600)] ++ back))
    assert {_ev, [_, :start]} = Ev.decide(ev, input([now: DateTime.add(@t0, 1_900)] ++ back))
  end

  test "a session started by hand is never stopped, only kept under the cap" do
    manual = [
      status: "charging",
      setpoint_a: 12.0,
      actual_a: 12.0,
      plan: nil,
      upcoming: [nil, nil]
    ]

    {ev, actions} = Ev.decide(%Ev{}, input(manual ++ [grid_w: 9_500, used_wh: 600.0]))
    assert actions == [{:set_current, 5}]
    refute :stop in actions

    # Room again: back up to what it was set to by hand, not more
    {_ev, actions} =
      Ev.decide(
        ev,
        input(
          manual ++
            [
              now: DateTime.add(@t0, 70),
              setpoint_a: 5.0,
              actual_a: 5.0,
              grid_w: 4_000,
              used_wh: 0.0,
              cap_w: 20_000
            ]
        )
      )

    assert actions == [{:set_current, 12}]
  end

  test "room left in the quarter hour (the battery covered its start) isn't for the car" do
    ev = %Ev{session: %{by_box: true, limit_a: 16}}

    # 6 minutes left, nothing imported yet: the quarter would allow 6.4 kW,
    # the cap only 3.84 kW; the house uses 1.2 kW, so the minimum
    charging = [
      status: "charging",
      setpoint_a: 5.0,
      actual_a: 5.0,
      grid_w: 4_650,
      remaining_h: 0.1
    ]

    assert {_ev, []} = Ev.decide(ev, input(charging))
  end

  test "nothing without a plan to charge, a plugged car or a switch" do
    assert {_ev, []} = Ev.decide(%Ev{}, input(plan: nil))
    assert {_ev, []} = Ev.decide(%Ev{}, input(status: "disconnected"))
    assert {_ev, []} = Ev.decide(%Ev{}, input(status: "complete"))
    assert {_ev, []} = Ev.decide(%Ev{}, input(has_switch: false))
  end
end
