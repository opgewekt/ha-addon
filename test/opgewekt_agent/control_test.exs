defmodule OpgewektAgent.ControlTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Control, Events, Store}

  @moduletag :tmp_dir

  @t0 ~U[2026-11-28 12:00:00Z]

  defp config(passed \\ ["battery_modes"]) do
    %{
      "version" => 3,
      "payload" => %{
        "safety" => %{"max_grid_import_w" => 4_000, "min_soc_pct" => 10},
        "assets" => [
          %{
            "id" => "p1",
            "kind" => "grid_meter",
            "entities" => %{"power" => %{"entity_id" => "sensor.p1", "direction" => "read"}}
          },
          %{
            "id" => "bat",
            "kind" => "battery",
            "passed_tests" => passed,
            "entities" => %{
              "power_charge" => %{"entity_id" => "sensor.charge", "direction" => "read"},
              "power_discharge" => %{"entity_id" => "sensor.discharge", "direction" => "read"},
              "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"},
              "mode_normal" => %{"entity_id" => "script.normal", "direction" => "write"},
              "mode_hold_discharge" => %{"entity_id" => "script.hold", "direction" => "write"},
              "mode_charge" => %{"entity_id" => "script.charge", "direction" => "write"}
            }
          }
        ]
      }
    }
  end

  # A plan for 12:00-13:00: charge from the grid up to 90 %
  defp plan(expires_at \\ "2026-11-28T13:00:00Z") do
    slots =
      for q <- 0..3 do
        %{
          "t" => @t0 |> DateTime.add(q * 900) |> DateTime.to_iso8601(),
          "battery" => %{
            "allow_grid_charge" => true,
            "soc_target_pct" => 90.0,
            "max_discharge_w" => 0.0
          }
        }
      end

    %{"version" => 7, "expires_at" => expires_at, "slots" => slots}
  end

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, data_dir: dir, name: nil})
    events = start_supervised!({Events, store: store, name: nil, notify: nil, started: false})
    test_pid = self()

    # The house: grid and battery as the test sets them; a clock the test moves
    {:ok, house} =
      Agent.start_link(fn -> %{grid: 3_800, charge: 2_600, discharge: 0, soc: 50, now: @t0} end)

    state_fun = fn
      "sensor.p1" -> %{"state" => to_string(Agent.get(house, & &1.grid))}
      "sensor.charge" -> %{"state" => to_string(Agent.get(house, & &1.charge))}
      "sensor.discharge" -> %{"state" => to_string(Agent.get(house, & &1.discharge))}
      "sensor.soc" -> %{"state" => to_string(Agent.get(house, & &1.soc))}
    end

    start = fn control ->
      start_supervised!(
        {Control,
         control: control,
         store: store,
         events: events,
         status: nil,
         state_fun: state_fun,
         available_fun: fn -> true end,
         activate: fn entity, variables ->
           send(test_pid, {:activated, entity})
           if variables != %{}, do: send(test_pid, {:variables, entity, variables})
           :ok
         end,
         clock: fn -> Agent.get(house, & &1.now) end,
         auto: false,
         name: nil},
        id: make_ref()
      )
    end

    set = fn changes -> Agent.update(house, &Map.merge(&1, Map.new(changes))) end
    later = fn seconds -> Agent.update(house, &%{&1 | now: DateTime.add(&1.now, seconds)}) end
    kinds = fn -> events |> Events.checkout(100) |> Enum.map(& &1["kind"]) end

    %{store: store, start: start, set: set, later: later, kinds: kinds}
  end

  test "follows the plan, keeps the mode alive, guards the peak and falls back", c do
    :ok = Store.put(c.store, :config, config())
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("on")

    assert %{mode: "charge", reason: "plan"} = Control.tick(control)
    assert_received {:activated, "script.charge"}
    assert %{"entity_id" => "script.normal"} = Store.get(c.store, :restore)
    assert Control.edge_mode(control) == "following_plan"

    # The same mode isn't written again within 30 s, then it is (keep-alive)
    c.later.(10)
    Control.tick(control)
    refute_received {:activated, _}
    c.later.(25)
    Control.tick(control)
    assert_received {:activated, "script.charge"}

    # The dryer starts: charging would push the quarter hour over 4 kW
    c.set.(grid: 5_800)
    c.later.(10)
    assert %{mode: "hold_discharge", reason: "peak_guard"} = Control.tick(control)
    assert_received {:activated, "script.hold"}

    # The plan runs out: back to normal, which the box undoes itself
    c.set.(grid: 1_200, charge: 0)
    c.later.(3_600)
    assert %{mode: "normal", edge_mode: :fallback} = Control.tick(control)
    assert_received {:activated, "script.normal"}
    assert Store.get(c.store, :restore) == nil

    assert [
             "battery_mode_changed",
             "safety_limit_hit",
             "battery_mode_changed",
             "fallback_entered",
             "battery_mode_changed"
           ] ==
             c.kinds.()
  end

  test "leaves a device alone while its test runs, and takes it back after", c do
    :ok = Store.put(c.store, :config, config())
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("on")

    Control.pause(control, "bat")
    Control.tick(control)
    refute_received {:activated, _}

    Control.resume(control, "bat")
    Control.tick(control)
    assert_received {:activated, "script.charge"}
  end

  test "a grid-target battery charges to the room under the cap, beside a busy house", c do
    config =
      update_in(config(), ["payload", "assets"], fn [meter, battery] ->
        [meter, Map.put(battery, "specs", %{"charges_to_grid_target" => true})]
      end)

    :ok = Store.put(c.store, :config, config)
    :ok = Store.put(c.store, :plan, plan())
    # Idle house 1.5 kW: a fixed 2.6 kW charge wouldn't fit under 4 kW
    c.set.(grid: 1_500, charge: 0)
    control = c.start.("on")

    assert %{mode: "charge", grid_w: 3_840} = Control.tick(control)
    assert_received {:activated, "script.charge"}
    assert_received {:variables, "script.charge", %{"grid_w" => 3_840}}

    # The inverter holds 3.84 kW; the target stays, so only the keep-alive
    c.set.(grid: 3_840, charge: 2_340)
    c.later.(10)
    Control.tick(control)
    refute_received {:activated, _}
    c.later.(25)
    Control.tick(control)
    assert_received {:variables, "script.charge", %{"grid_w" => 3_840}}

    # The house takes more than the inverter can absorb (5 kW for 4 minutes):
    # the room left in the quarter hour shrinks, and the target with it
    c.set.(grid: 5_000, charge: 2_340)

    for _ <- 1..24 do
      c.later.(10)
      Control.tick(control)
    end

    assert %{mode: "charge", grid_w: target} = Control.tick(control)
    assert target < 3_500

    written =
      Stream.repeatedly(fn ->
        receive do
          {:variables, "script.charge", %{"grid_w" => w}} -> w
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    assert written != []
    assert List.last(written) < 3_600
    assert written == Enum.sort(written, :desc)
  end

  test "sells: discharges at the planned power down to the slot's target", c do
    config =
      update_in(config(), ["payload", "assets"], fn [meter, battery] ->
        [
          meter,
          put_in(battery, ["entities", "mode_discharge"], %{
            "entity_id" => "script.discharge",
            "direction" => "write"
          })
        ]
      end)

    selling = fn watts ->
      update_in(plan(), ["slots"], fn slots ->
        Enum.map(slots, fn slot ->
          %{
            slot
            | "battery" => %{
                "allow_grid_charge" => false,
                "soc_target_pct" => 40.0,
                "max_discharge_w" => watts,
                "discharge_w" => watts
              }
          }
        end)
      end)
    end

    :ok = Store.put(c.store, :config, config)
    :ok = Store.put(c.store, :plan, selling.(6_000.0))
    c.set.(grid: -5_000, charge: 0, discharge: 6_000, soc: 80)
    control = c.start.("on")

    assert %{mode: "discharge", reason: "plan", power_w: 6_000} = Control.tick(control)
    assert_received {:variables, "script.discharge", %{"power_w" => 6_000}}

    # A new plan with less to sell: written at once
    :ok = Store.put(c.store, :plan, selling.(3_000.0))
    c.later.(10)
    assert %{mode: "discharge", power_w: 3_000} = Control.tick(control)
    assert_received {:variables, "script.discharge", %{"power_w" => 3_000}}

    # At the slot's target the battery only covers the house again
    c.set.(soc: 40)
    c.later.(10)
    assert %{mode: "normal", power_w: nil} = Control.tick(control)
    assert_received {:activated, "script.normal"}
  end

  test "sells with a grid-target battery: the export target is the power minus the house", c do
    config =
      update_in(config(), ["payload", "assets"], fn [meter, battery] ->
        battery =
          battery
          |> Map.put("specs", %{"charges_to_grid_target" => true})
          |> put_in(["entities", "mode_discharge"], %{
            "entity_id" => "script.discharge",
            "direction" => "write"
          })

        [meter, battery]
      end)

    plan =
      update_in(plan(), ["slots"], fn slots ->
        Enum.map(slots, fn slot ->
          %{
            slot
            | "battery" => %{
                "soc_target_pct" => 40.0,
                "max_discharge_w" => 6_000.0,
                "discharge_w" => 6_000.0
              }
          }
        end)
      end)

    :ok = Store.put(c.store, :config, config)
    :ok = Store.put(c.store, :plan, plan)
    # House 1.2 kW with the battery idle
    c.set.(grid: 1_200, charge: 0, discharge: 0, soc: 80)
    control = c.start.("on")

    assert %{mode: "discharge", power_w: 6_000, export_w: 4_800} = Control.tick(control)

    assert_received {:variables, "script.discharge", %{"power_w" => 6_000, "export_w" => 4_800}}
  end

  test "dry_run decides and records, but writes nothing", c do
    :ok = Store.put(c.store, :config, config())
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("dry_run")

    assert %{mode: "charge"} = Control.tick(control)
    refute_received {:activated, _}
    assert Store.get(c.store, :restore) == nil
    assert ["battery_mode_changed"] == c.kinds.()
  end

  test "off only watches: no writes, no events, edge mode unknown", c do
    :ok = Store.put(c.store, :config, config())
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("off")

    assert %{mode: "charge"} = Control.tick(control)
    refute_received {:activated, _}
    assert c.kinds.() == []
    assert Control.edge_mode(control) == "unknown"
  end

  test "a battery without a passed battery_modes test isn't controlled", c do
    :ok = Store.put(c.store, :config, config(["battery_reading"]))
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("on")

    assert Control.tick(control) == nil
    refute_received {:activated, _}
  end

  test "without a plan the box leaves a battery it didn't touch alone", c do
    :ok = Store.put(c.store, :config, config())
    control = c.start.("on")

    assert %{mode: "normal", edge_mode: :fallback} = Control.tick(control)
    refute_received {:activated, _}
  end

  test "missing readings for a minute: safe_stop, battery back to normal", c do
    :ok = Store.put(c.store, :config, config())
    :ok = Store.put(c.store, :plan, plan())
    control = c.start.("on")
    Control.tick(control)
    assert_received {:activated, "script.charge"}

    c.set.(grid: "unavailable", soc: "unavailable")
    c.later.(30)
    assert %{mode: "charge"} = Control.tick(control)
    c.later.(40)
    assert %{mode: "normal", edge_mode: :safe_stop} = Control.tick(control)
    assert_received {:activated, "script.normal"}
  end

  describe "the car" do
    defp ev_config do
      put_in(config(), ["payload", "assets"], [
        hd(config()["payload"]["assets"]),
        %{
          "id" => "ev",
          "kind" => "ev_charger",
          "passed_tests" => ["ev_current_limit"],
          "specs" => %{"min_current_a" => 5, "max_current_a" => 16, "phases" => 3},
          "entities" => %{
            "status" => %{"entity_id" => "sensor.car_status", "direction" => "read"},
            "current" => %{"entity_id" => "sensor.car_current", "direction" => "read"},
            "current_limit" => %{"entity_id" => "number.car_limit", "direction" => "write"},
            "charge_switch" => %{"entity_id" => "switch.car_charge", "direction" => "write"}
          }
        }
      ])
    end

    # Car charging planned 12:00-13:00, in a window from 12:00 until 12:10
    defp ev_plan(windows \\ [{"2026-11-28T12:00:00Z", "2026-11-28T12:10:00Z"}]) do
      slots =
        for q <- 0..3 do
          %{
            "t" => @t0 |> DateTime.add(q * 900) |> DateTime.to_iso8601(),
            "ev" => %{"mode" => "charge", "max_current_a" => 16.0, "phases" => 3}
          }
        end

      %{
        "version" => 8,
        "expires_at" => "2026-11-28T13:00:00Z",
        "slots" => slots,
        "ev" => %{
          "follow_schedule" => true,
          "windows" =>
            for(
              {from, until} <- windows,
              do: %{"from" => from, "until" => until, "energy_wh" => 5_000}
            )
        }
      }
    end

    defp start_car(c, car_status, connected \\ "on") do
      test_pid = self()

      car_state = fn
        "sensor.p1" -> %{"state" => "1200"}
        "sensor.car_status" -> %{"state" => car_status}
        "binary_sensor.wc_connected" -> %{"state" => connected}
        "number.car_limit" -> %{"state" => "16"}
        "sensor.car_current" -> %{"state" => "0"}
        _ -> nil
      end

      start_supervised!(
        {Control,
         control: "on",
         store: c.store,
         events: nil,
         status: nil,
         state_fun: car_state,
         available_fun: fn -> true end,
         activate: fn _ -> :ok end,
         set_number: fn entity, value -> send(test_pid, {:set_number, entity, value}) && :ok end,
         switch: fn entity, on? -> send(test_pid, {:switch, entity, on?}) && :ok end,
         clock: fn -> @t0 end,
         auto: false,
         name: nil},
        id: make_ref()
      )
    end

    test "starts the car once when its window starts, at a current that fits", c do
      :ok = Store.put(c.store, :config, ev_config())
      :ok = Store.put(c.store, :plan, ev_plan())
      control = start_car(c, "stopped")

      Control.tick(control)
      # 4 kW cap, 1.2 kW house: the minimum, then the switch
      assert_received {:set_number, "number.car_limit", 5}
      assert_received {:switch, "switch.car_charge", true}

      Control.tick(control)
      refute_received {:switch, _, _}
    end

    test "keeps the charger's state for live readings", c do
      :ok = Store.put(c.store, :config, ev_config())
      :ok = Store.put(c.store, :plan, ev_plan())
      control = start_car(c, "stopped")
      assert Control.ev_live(control) == []

      Control.tick(control)

      assert [
               %{
                 "asset_id" => "ev",
                 "plugged" => true,
                 "charging" => false,
                 "power_w" => +0.0,
                 "schedule" => "in_window",
                 "energy_wh" => 5_000
               }
             ] = Control.ev_live(control)

      # Under a test the charger is left alone, and so is its state
      Control.pause(control, "ev")
      Control.tick(control)
      assert Control.ev_live(control) == []
    end

    test "stops a car that charges outside its windows", c do
      :ok = Store.put(c.store, :config, ev_config())
      :ok = Store.put(c.store, :plan, ev_plan([{"2026-11-28T22:35:00Z", "2026-11-28T22:45:00Z"}]))
      control = start_car(c, "charging")

      Control.tick(control)
      assert_received {:switch, "switch.car_charge", false}
    end

    test "leaves a car alone that charges at another charger", c do
      connected = %{"entity_id" => "binary_sensor.wc_connected", "direction" => "read"}

      config =
        update_in(ev_config(), ["payload", "assets"], fn [grid, ev] ->
          [grid, put_in(ev, ["entities", "connected"], connected)]
        end)

      :ok = Store.put(c.store, :config, config)
      :ok = Store.put(c.store, :plan, ev_plan([{"2026-11-28T22:35:00Z", "2026-11-28T22:45:00Z"}]))
      control = start_car(c, "charging", "off")

      Control.tick(control)
      refute_received {:switch, _, _}
      refute_received {:set_number, _, _}
    end

    test "whether a car is plugged into this charger" do
      state = fn value ->
        %{state_fun: fn "binary_sensor.wc" -> value && %{"state" => value} end}
      end

      mapping = %{"entity_id" => "binary_sensor.wc"}

      assert Control.connected(state.("on"), nil) == nil
      assert Control.connected(state.("on"), mapping)
      refute Control.connected(state.("off"), mapping)
      refute Control.connected(state.("unavailable"), mapping)
      refute Control.connected(state.(nil), mapping)

      # A charger's status sensor works too
      assert Control.connected(state.("charging"), mapping)
      refute Control.connected(state.("not_connected"), mapping)
    end

    test "reads the schedule from a running plan only" do
      plan = ev_plan()
      assert %{follow: true, windows: [%{energy_wh: 5_000}]} = Control.ev_schedule(plan, @t0)
      assert Control.ev_schedule(plan, ~U[2026-11-28 14:00:00Z]) == nil
      assert Control.ev_schedule(Map.delete(plan, "ev"), @t0) == nil
      assert Control.ev_schedule(nil, @t0) == nil
    end
  end
end
