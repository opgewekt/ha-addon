defmodule OpgewektAgent.Control.EvTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Control.Ev

  @t0 ~U[2026-11-28 22:35:00Z]

  # One window: 22:35 until 22:45 UTC, 5 kWh
  @window %{from: @t0, until: DateTime.add(@t0, 600), energy_wh: 5_000}

  defp input(overrides) do
    Map.merge(
      %{
        now: @t0,
        status: "stopped",
        setpoint_a: 16.0,
        actual_a: nil,
        car_w: nil,
        plan: %{"mode" => "charge", "max_current_a" => 16.0},
        schedule: %{follow: true, windows: [@window]},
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

  defp at(seconds), do: DateTime.add(@t0, seconds)

  defp charging(amps \\ 16.0),
    do: [status: "charging", setpoint_a: amps, actual_a: amps, cap_w: 20_000]

  test "starts once when a window starts, at a current that fits, then only adjusts it" do
    # House 1.2 kW, 4 kW cap: (3840 - 1200) / 690 = 3 A, so the minimum
    {ev, actions} = Ev.decide(%Ev{}, input([]))
    assert actions == [{:set_current, 5}, :start]

    # Starting takes a while: no second start
    assert {ev, []} = Ev.decide(ev, input(now: at(10), setpoint_a: 5.0))

    # Charging at 5 A: nothing to change
    charging = [status: "charging", setpoint_a: 5.0, actual_a: 5.0, grid_w: 4_650]
    assert {ev, []} = Ev.decide(ev, input([now: at(70)] ++ charging))

    # The battery covers part of the house: room for more current
    {ev, actions} = Ev.decide(ev, input(charging ++ [now: at(140), grid_w: 2_900]))
    assert actions == [{:set_current, 6}]

    # Never twice within a minute
    assert {_ev, []} = Ev.decide(ev, input(charging ++ [now: at(160), grid_w: 2_000]))
  end

  test "stops a car that charges outside the schedule, also one that started by itself" do
    # Plugged in at 21:00: the car starts by itself
    {ev, actions} = Ev.decide(%Ev{}, input([now: ~U[2026-11-28 21:00:00Z]] ++ charging()))
    assert actions == [{:stop, "outside_schedule"}]

    # The charger is slow to follow: no second stop within a minute
    assert {ev, []} = Ev.decide(ev, input([now: ~U[2026-11-28 21:00:30Z]] ++ charging()))

    # Stopped; nothing happens until the window starts
    assert {ev, []} = Ev.decide(ev, input(now: ~U[2026-11-28 21:30:00Z]))
    assert {_ev, [{:set_current, 5}, :start]} = Ev.decide(ev, input([]))
  end

  test "a car charging at another charger is left alone, outside and in a window" do
    # Charging at the office: the car's status says charging, the wall
    # connector at home says no car
    away = [connected: false, grid_w: 20_000] ++ charging(10.0)

    assert {ev, []} = Ev.decide(%Ev{}, input([now: ~U[2026-11-28 15:00:00Z]] ++ away))
    assert ev.session == nil

    # In a window: no start, no current, no energy counted
    assert {ev, []} = Ev.decide(ev, input(away))
    assert {ev, []} = Ev.decide(ev, input([now: at(30)] ++ away))

    assert Ev.schedule_state(ev, input([now: at(30)] ++ away)) ==
             {:in_window, @window.until, 0.0, 5_000}

    # Home and plugged into the wall connector: the schedule applies again
    assert {_ev, [{:stop, "outside_schedule"}]} =
             Ev.decide(
               %Ev{},
               input([now: ~U[2026-11-28 15:00:00Z], connected: true] ++ charging())
             )

    assert {_ev, [{:set_current, 5}, :start]} = Ev.decide(ev, input(now: at(90), connected: true))
  end

  test "a car the box stopped and that leaves for another charger is forgotten" do
    outside = [now: ~U[2026-11-28 21:00:00Z], connected: true] ++ charging()
    {ev, [{:stop, "outside_schedule"}]} = Ev.decide(%Ev{}, input(outside))
    assert ev.stopped_by_box

    {ev, []} = Ev.decide(ev, input(now: ~U[2026-11-28 21:10:00Z], connected: false))
    refute ev.stopped_by_box
  end

  test "a car that keeps charging after a stop gets the next stop only after 5 minutes" do
    outside = [now: ~U[2026-11-29 07:17:00Z]] ++ charging()
    {ev, [{:stop, "outside_schedule"}]} = Ev.decide(%Ev{}, input(outside))

    # Its cloud connection is slow: still charging a few minutes later
    for s <- [60, 120, 240] do
      assert {_ev, []} =
               Ev.decide(ev, input(Keyword.put(outside, :now, DateTime.add(outside[:now], s))))
    end

    assert {_ev, [{:stop, "outside_schedule"}]} =
             Ev.decide(ev, input(Keyword.put(outside, :now, DateTime.add(outside[:now], 300))))
  end

  test "counts the energy from the current, finer than a power sensor in whole kW" do
    window = %{@window | energy_wh: 100}
    schedule = [schedule: %{follow: true, windows: [window]}]
    # 5 A on 3 phases is 3.45 kW; the sensor says 4 kW
    car = [status: "charging", setpoint_a: 5.0, actual_a: 5.0, car_w: 4_000, cap_w: 20_000]

    {ev, _actions} = Ev.decide(%Ev{}, input(schedule ++ car))
    {ev, _actions} = Ev.decide(ev, input(schedule ++ car ++ [now: at(60)]))
    # 3.45 kW for 100 s is 95.8 Wh (4 kW would be 111 Wh)
    {ev, _actions} = Ev.decide(ev, input(schedule ++ car ++ [now: at(100)]))
    assert_in_delta ev.window.delivered_wh, 95.8, 0.1
  end

  test "stops the car when the window ends" do
    {ev, [_, :start]} = Ev.decide(%Ev{}, input([]))
    {ev, []} = Ev.decide(ev, input([now: at(70)] ++ charging()))
    assert {_ev, [{:stop, "window_ended"}]} = Ev.decide(ev, input([now: at(600)] ++ charging()))
  end

  test "stops the car once it has the window's energy, and doesn't start it again" do
    window = %{@window | until: DateTime.add(@t0, 7_200), energy_wh: 1_000}
    schedule = [schedule: %{follow: true, windows: [window]}]

    # 11 kW measured by the charger: 1 kWh after about 5.5 minutes
    {ev, [_, :start]} = Ev.decide(%Ev{}, input(schedule))

    ev =
      Enum.reduce(1..32, ev, fn n, ev ->
        {ev, actions} =
          Ev.decide(ev, input(schedule ++ charging() ++ [now: at(n * 10), car_w: 11_000]))

        refute Enum.any?(actions, &match?({:stop, _}, &1))
        ev
      end)

    assert {ev, [{:stop, "energy_reached"}]} =
             Ev.decide(ev, input(schedule ++ charging() ++ [now: at(330), car_w: 11_000]))

    assert {_ev, []} = Ev.decide(ev, input(schedule ++ [now: at(600)]))
  end

  test "a car charging by hand in a window charges on, until the window's energy" do
    window = %{@window | energy_wh: 100}
    schedule = [schedule: %{follow: true, windows: [window]}]

    {ev, []} = Ev.decide(%Ev{}, input(schedule ++ charging()))
    # Without a power reading the current counts: 16 A on 3 phases is 11 kW
    {ev, []} = Ev.decide(ev, input(schedule ++ charging() ++ [now: at(10)]))
    {ev, []} = Ev.decide(ev, input(schedule ++ charging() ++ [now: at(20)]))

    assert {_ev, [{:stop, "energy_reached"}]} =
             Ev.decide(ev, input(schedule ++ charging() ++ [now: at(40)]))
  end

  test "a car stopped in the app during the box's session isn't started again" do
    {ev, [_, :start]} = Ev.decide(%Ev{}, input([]))
    {ev, []} = Ev.decide(ev, input([now: at(70)] ++ charging()))
    assert {_ev, []} = Ev.decide(ev, input(now: at(200)))
  end

  test "ignoring the schedule: never stops the car, and undoes the box's own stop" do
    ignored = [schedule: %{follow: false, windows: []}, now: ~U[2026-11-28 21:00:00Z]]

    # A car charging when plugged in charges on, kept under the cap
    {_ev, actions} = Ev.decide(%Ev{}, input(ignored ++ [status: "charging", setpoint_a: 16.0]))
    assert actions == [{:set_current, 5}]

    # Stopped by the box before the schedule was switched off: started again
    stopped = %Ev{stopped_by_box: true}
    assert {ev, [_, :start]} = Ev.decide(stopped, input(ignored))

    # Unplugged: forgotten
    {ev, []} =
      Ev.decide(
        %{ev | session: nil, stopped_by_box: true},
        input(ignored ++ [status: "disconnected"])
      )

    refute ev.stopped_by_box
  end

  test "no schedule (no plan): never starts or stops the car" do
    assert {_ev, []} = Ev.decide(%Ev{}, input(schedule: nil))

    {_ev, actions} = Ev.decide(%Ev{}, input([schedule: nil] ++ charging()))
    refute Enum.any?(actions, &match?({:stop, _}, &1))
  end

  test "a peak lowers the current to the minimum, but never stops the session" do
    ev = %Ev{session: %{by_box: true, limit_a: 16}}
    peak = [status: "charging", setpoint_a: 10.0, actual_a: 10.0, grid_w: 9_000, used_wh: 900.0]
    assert {_ev, [{:set_current, 5}]} = Ev.decide(ev, input(peak))
  end

  test "a session started by hand with the schedule ignored goes back to its own current" do
    manual = [
      status: "charging",
      setpoint_a: 12.0,
      actual_a: 12.0,
      schedule: %{follow: false, windows: []}
    ]

    {ev, actions} = Ev.decide(%Ev{}, input(manual ++ [grid_w: 9_500, used_wh: 600.0]))
    assert actions == [{:set_current, 5}]

    # Room again: back up to what it was set to by hand, not more
    {_ev, actions} =
      Ev.decide(
        ev,
        input(
          manual ++
            [
              now: at(70),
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

  test "nothing without a plugged car, with a full car or without a switch" do
    assert {_ev, []} = Ev.decide(%Ev{}, input(status: "disconnected"))
    assert {_ev, []} = Ev.decide(%Ev{}, input(status: "complete"))
    assert {_ev, []} = Ev.decide(%Ev{}, input(has_switch: false))
    assert {_ev, []} = Ev.decide(%Ev{}, input([has_switch: false, now: at(-600)] ++ charging()))
  end

  test "the schedule's state for the status page" do
    assert Ev.schedule_state(%Ev{}, input(schedule: nil)) == :no_schedule
    assert Ev.schedule_state(%Ev{}, input(schedule: %{follow: false, windows: []})) == :ignored
    assert Ev.schedule_state(%Ev{}, input(now: at(-60))) == :outside_window
    assert {:in_window, _until, +0.0, 5_000} = Ev.schedule_state(%Ev{}, input([]))
  end

  test "the charger's state for the platform's live readings" do
    # In a window, charging: the energy the car took so far
    {ev, _actions} = Ev.decide(%Ev{}, input(charging(10.0)))
    {ev, _actions} = Ev.decide(ev, input(charging(10.0) ++ [now: at(36)]))

    assert %{
             "status" => "charging",
             "plugged" => true,
             "charging" => true,
             "power_w" => 6_900.0,
             "schedule" => "in_window",
             "until" => "2026-11-28T22:45:00Z",
             "energy_wh" => 5_000,
             "delivered_wh" => 69.0
           } = Ev.live(ev, input(charging(10.0) ++ [now: at(36)]))

    # Outside the window, unplugged
    assert %{"plugged" => false, "charging" => false, "schedule" => "outside_window"} =
             live = Ev.live(%Ev{}, input(status: "disconnected", now: at(-60)))

    refute Map.has_key?(live, "delivered_wh")

    # At another charger: neither plugged in nor charging here, no power
    assert %{"plugged" => false, "charging" => false, "power_w" => nil} =
             Ev.live(%Ev{}, input(charging() ++ [connected: false]))

    # No current, no power sensor; no plan
    assert %{"power_w" => nil, "plugged" => nil, "schedule" => "none"} =
             Ev.live(%Ev{}, input(status: nil, schedule: nil))

    assert %{"schedule" => "ignored", "power_w" => 2_000.0} =
             Ev.live(%Ev{}, input(car_w: 2_000, schedule: %{follow: false, windows: []}))
  end
end
