defmodule OpgewektAgent.Control.SunnyBoyTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Control, Status, Store}
  alias OpgewektAgent.Commissioning.BatteryModes

  @moduletag :tmp_dir
  @now ~U[2026-12-22 10:00:00Z]

  defp sensor(name), do: %{"entity_id" => "sensor." <> name, "direction" => "read"}

  defp asset do
    modes =
      for mode <- ~w(normal hold_charge hold_discharge charge discharge), into: %{} do
        {"mode_" <> mode,
         %{"entity_id" => "script.opgewekt_sbse_" <> mode, "direction" => "write"}}
      end

    %{
      "id" => "battery",
      "kind" => "battery",
      "adapter" => "sma_sbse",
      "passed_tests" => ["battery_modes"],
      "specs" => %{"max_charge_w" => 5000, "max_discharge_w" => 4500, "min_soc_pct_hw" => 12},
      "entities" =>
        Map.merge(modes, %{
          "power_charge" => sensor("charge"),
          "power_discharge" => sensor("discharge"),
          "soc" => sensor("soc")
        })
    }
  end

  defp plan(store, battery) do
    Store.put(store, :plan, %{
      "slots" => [%{"t" => DateTime.to_iso8601(@now), "battery" => battery}]
    })
  end

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, data_dir: dir, name: nil})
    status = start_supervised!({Status, name: nil})
    Status.update(status, %{connection: :connected})
    grid = %{"id" => "grid", "kind" => "grid_meter", "entities" => %{"power" => sensor("p1")}}

    config = %{
      "payload" => %{
        "assets" => [grid, asset()],
        "safety" => %{"min_soc_pct" => 11, "max_grid_import_w" => 4000}
      }
    }

    Store.put(store, :config, config)
    pid = self()

    house =
      start_supervised!(
        {Agent, fn -> %{"p1" => 800, "charge" => 0, "discharge" => 0, "soc" => 50, now: @now} end}
      )

    set = fn changes -> Agent.update(house, &Map.merge(&1, changes)) end

    control =
      start_supervised!(
        {Control,
         name: nil,
         store: store,
         events: nil,
         status: status,
         auto: false,
         control: "on",
         available_fun: fn -> true end,
         clock: fn -> Agent.get(house, & &1.now) end,
         state_fun: fn "sensor." <> id ->
           Agent.get(house, fn data ->
             %{
               "state" => to_string(data[id]),
               "last_updated" => DateTime.to_iso8601(Map.get(data, {:at, id}, data.now)),
               "attributes" => %{"unit_of_measurement" => "kW"}
             }
           end)
         end,
         activate: fn id, vars ->
           send(pid, {:write, id, vars})
           :ok
         end}
      )

    %{control: control, set: set, status: status, store: store, config: config}
  end

  test "P1 self-consumption removes battery feedback and refreshes normal even without a plan",
       c do
    assert %{mode: "normal", edge_mode: :fallback, setpoint_w: 725} = Control.tick(c.control)
    assert_received {:write, "script.opgewekt_sbse_normal", %{"setpoint_w" => 725}}
    assert Store.get(c.store, :restore) == %{"entity_id" => "script.opgewekt_sbse_normal"}
    c.set.(%{"p1" => 75, "discharge" => 725, now: DateTime.add(@now, 10)})
    Control.tick(c.control)
    refute_received {:write, _, _}
    c.set.(%{now: DateTime.add(@now, 30)})
    Control.tick(c.control)
    assert_received {:write, _, %{"setpoint_w" => 725}}
    c.set.(%{"p1" => -1125, now: DateTime.add(@now, 32)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{"p1" => -400, "discharge" => 0, now: DateTime.add(@now, 40)})
    assert %{setpoint_w: -400} = Control.tick(c.control)
    assert_received {:write, _, %{"setpoint_w" => -400}}
    c.set.(%{"p1" => 0, "charge" => 400, now: DateTime.add(@now, 50)})
    assert %{setpoint_w: -400} = Control.tick(c.control)
  end

  test "a sudden load drop cuts discharge on the next fast tick without chasing stale feedback",
       c do
    c.set.(%{"p1" => 2537})
    assert %{setpoint_w: 2462} = Control.tick(c.control)
    assert_received {:write, _, %{"setpoint_w" => 2462}}

    # Replay the observed 1967 W export, even during settling.
    c.set.(%{"p1" => -1967, "discharge" => 2446, now: DateTime.add(@now, 2)})
    send(c.control, {:sbse_tick, System.monotonic_time(:millisecond) + 1500})
    assert_receive {:write, "script.opgewekt_sbse_normal", %{"setpoint_w" => 404}}

    # Same P1 report; then a newer P1 reading but the old battery power.
    c.set.(%{{:at, "p1"} => DateTime.add(@now, 2), now: DateTime.add(@now, 4)})
    assert %{setpoint_w: 404} = Control.tick(c.control)

    c.set.(%{
      {:at, "p1"} => DateTime.add(@now, 10),
      {:at, "discharge"} => DateTime.add(@now, 2),
      "p1" => 80,
      now: DateTime.add(@now, 10)
    })

    assert %{setpoint_w: 404} = Control.tick(c.control)
    refute_received {:write, _, _}

    c.set.(%{
      {:at, "discharge"} => DateTime.add(@now, 11),
      "discharge" => 401,
      now: DateTime.add(@now, 12)
    })

    assert %{setpoint_w: 404} = Control.tick(c.control)
    refute_received {:write, _, _}
  end

  test "a frozen P1, stale active battery leg or contradictory flows request idle", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)
    later = DateTime.add(@now, 20)
    c.set.(%{{:at, "p1"} => @now, now: later})
    assert %{edge_mode: :safe_stop, setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{{:at, "p1"} => later, {:at, "charge"} => @now, "charge" => 200})
    assert %{edge_mode: :safe_stop, setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{{:at, "charge"} => later, "discharge" => 200})
    assert %{edge_mode: :safe_stop, setpoint_w: 0} = Control.tick(c.control)
  end

  test "split P1 accepts an old inactive leg, but not simultaneous import and export", c do
    pair = %{
      "entity_ids" => ["sensor.p1", "sensor.feed"],
      "direction" => "read",
      "operation" => "subtract",
      "unit" => "kW",
      "scale" => 1000
    }

    [grid, battery] = c.config["payload"]["assets"]
    grid = put_in(grid, ["entities", "power"], pair)
    Store.put(c.store, :config, put_in(c.config, ["payload", "assets"], [grid, battery]))
    c.set.(%{"p1" => 0.8, "feed" => 0, {:at, "feed"} => DateTime.add(@now, -600)})
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"feed" => 0.5, {:at, "feed"} => @now})
    assert %{edge_mode: :safe_stop, setpoint_w: 0} = Control.tick(c.control)
  end

  test "cold solar charge holds through a delayed start and a ramp within tolerance", c do
    for t <- 0..66//2 do
      c.set.(%{"p1" => if(t == 0, do: -500, else: -800), now: DateTime.add(@now, t)})
      assert %{setpoint_w: -500} = Control.tick(c.control)
    end

    # Initial write and two keepalives, not a series of restarts.
    for _ <- 1..3, do: assert_received({:write, _, %{"setpoint_w" => -500}})
    refute_received {:write, _, _}

    for {t, w} <- [{68, 74}, {70, 125}, {78, 202}, {80, 283}, {82, 283}, {84, 364}, {90, 441}] do
      c.set.(%{"p1" => w - 500, "charge" => w, now: DateTime.add(@now, t)})
      assert %{setpoint_w: -500} = Control.tick(c.control)
    end

    c.set.(%{"p1" => -200, "charge" => 500, now: DateTime.add(@now, 98)})
    assert %{setpoint_w: -700} = Control.tick(c.control)
  end

  test "the measured cold-start ramp reaches tolerance without a stop or target increase", c do
    # Replay the measured battery curve against a simulated 500 W solar
    # surplus. Repeat the last HA sample until a new reading arrives.
    curve = [
      {0, 0},
      {67, 73.81},
      {70, 125.04},
      {77, 202.14},
      {80, 282.99},
      {87, 363.69},
      {90, 440.65}
    ]

    for t <- 0..90//2 do
      {at, w} = Enum.find(Enum.reverse(curve), fn {at, _} -> at <= t end)

      c.set.(%{
        "p1" => w - 500,
        "charge" => w,
        {:at, "charge"} => DateTime.add(@now, at),
        now: DateTime.add(@now, t)
      })

      assert %{setpoint_w: -500} = Control.tick(c.control)
    end

    for _ <- 1..4,
        do: assert_received({:write, "script.opgewekt_sbse_normal", %{"setpoint_w" => -500}})

    refute_received {:write, _, _}

    # Once within tolerance, the ordinary tracking timeout is back.
    c.set.(%{
      "charge" => 150,
      {:at, "charge"} => DateTime.add(@now, 106),
      "p1" => -350,
      now: DateTime.add(@now, 106)
    })

    assert %{setpoint_w: 0} = Control.tick(c.control)
  end

  test "fresh cumulative 50 W progress renews the stall timer, not the 60 s ramp limit", c do
    for {t, w} <- [
          {0, 0},
          {20, 50},
          {30, 75},
          {35, 100},
          {45, 150},
          {55, 200},
          {65, 250},
          {75, 300},
          {79, 310}
        ] do
      c.set.(%{"p1" => 800 - w, "discharge" => w, now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{"p1" => 450, "discharge" => 350, now: DateTime.add(@now, 80)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
  end

  test "a smaller target, duplicate timestamp and sub-threshold movement cannot mask a stall",
       c do
    for {t, at, load, w, expected} <- [
          {0, 0, 800, 0, 725},
          {20, 20, 800, 125, 725},
          {26, 26, 650, 125, 575},
          {28, 26, 650, 200, 575},
          {32, 32, 850, 174, 575},
          {35, 35, 850, 125, 0}
        ] do
      c.set.(%{
        "p1" => load - w,
        "discharge" => w,
        {:at, "discharge"} => DateTime.add(@now, at),
        now: DateTime.add(@now, t)
      })

      assert %{setpoint_w: ^expected} = Control.tick(c.control)
    end

    c.set.(%{"p1" => 800, "discharge" => 0, now: DateTime.add(@now, 40)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
  end

  test "progress after the stall deadline cannot revive a ramp", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"p1" => 675, "discharge" => 125, now: DateTime.add(@now, 20)})
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"p1" => 600, "discharge" => 200, now: DateTime.add(@now, 36)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
  end

  test "a stale active reading still safe-stops during an otherwise progressing ramp", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)

    for {t, w} <- [{20, 75}, {30, 150}] do
      c.set.(%{"p1" => 800 - w, "discharge" => w, now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{{:at, "discharge"} => DateTime.add(@now, 20), now: DateTime.add(@now, 36)})
    assert %{setpoint_w: 0, edge_mode: :safe_stop} = Control.tick(c.control)
    assert_received {:write, "script.opgewekt_sbse_normal", %{"setpoint_w" => 0}}
  end

  test "loss of solar surplus immediately cancels a charge ramp", c do
    c.set.(%{"p1" => -500})
    assert %{setpoint_w: -500} = Control.tick(c.control)
    c.set.(%{"charge" => 125, "p1" => -375, now: DateTime.add(@now, 20)})
    assert %{setpoint_w: -500} = Control.tick(c.control)
    c.set.(%{"charge" => 175, "p1" => 800, now: DateTime.add(@now, 22)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
  end

  test "opposite power stops an active ramp even after progress", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)

    for {t, w} <- [{20, 75}, {30, 150}] do
      c.set.(%{"p1" => 800 - w, "discharge" => w, now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{"discharge" => 0, "charge" => 20, now: DateTime.add(@now, 32)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
  end

  test "a response at the wake deadline is accepted and a later loss is not a new cold start",
       c do
    for t <- [0, 30, 60, 90, 118] do
      c.set.(%{now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{"p1" => 75, "discharge" => 725, now: DateTime.add(@now, 120)})
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"p1" => 800, "discharge" => 0, now: DateTime.add(@now, 136)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
  end

  test "a sleeping battery follows smaller requests immediately, never larger or reversed", c do
    for {t, grid, expected} <- [
          {0, 800, 725},
          {2, 400, 325},
          {4, 1500, 325},
          {6, -800, 0},
          {12, -800, -800},
          {14, -220, -220},
          {16, -1000, -220},
          {18, 600, 0}
        ] do
      c.set.(%{"p1" => grid, now: DateTime.add(@now, t)})
      assert %{setpoint_w: ^expected} = Control.tick(c.control)
    end
  end

  test "neither keepalives nor reductions reset the wake deadline in either direction", c do
    for {offset, grid, initial, reduced} <- [{0, 800, 725, 325}, {300, -800, -800, -400}] do
      for t <- 0..118//2 do
        c.set.(%{
          "p1" => if(t < 64, do: grid, else: div(grid, 2)),
          now: DateTime.add(@now, offset + t)
        })

        expected = if t < 64, do: initial, else: reduced
        assert %{setpoint_w: ^expected} = Control.tick(c.control)
      end

      for t <- [120, 122, 150, 180, 210, 238] do
        c.set.(%{"p1" => grid, now: DateTime.add(@now, offset + t)})
        assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
      end

      c.set.(%{now: DateTime.add(@now, offset + 240)})
      assert %{setpoint_w: ^initial} = Control.tick(c.control)
      c.set.(%{"p1" => 0, now: DateTime.add(@now, offset + 242)})
      assert %{setpoint_w: 0} = Control.tick(c.control)
    end
  end

  test "a late partial response gets a tracking window, not a second wake window", c do
    for t <- [0, 30, 60, 78] do
      c.set.(%{now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    for t <- [80, 86, 94] do
      c.set.(%{"p1" => 700, "discharge" => 100, now: DateTime.add(@now, t)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{now: DateTime.add(@now, 96)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
  end

  test "opposite flow aborts a wake, stale P1 still stops and scheduled charging is independent",
       c do
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"charge" => 20, now: DateTime.add(@now, 2)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
    c.set.(%{"charge" => 0, {:at, "p1"} => @now, now: DateTime.add(@now, 16)})
    assert %{setpoint_w: 0, edge_mode: :safe_stop} = Control.tick(c.control)
    c.set.(%{{:at, "p1"} => DateTime.add(@now, 18), now: DateTime.add(@now, 18)})
    assert %{setpoint_w: 0, reason: "wake_cooldown"} = Control.tick(c.control)
    plan(c.store, %{"allow_grid_charge" => true, "max_charge_w" => 500})

    for t <- 20..170//2 do
      now = DateTime.add(@now, t)
      c.set.(%{{:at, "p1"} => now, now: now})
      assert %{mode: "charge", setpoint_w: -500} = Control.tick(c.control)
    end
  end

  test "SOC floor cancels a pending discharge and charge cutoff cancels solar charging", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"soc" => 12, now: DateTime.add(@now, 2)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{"p1" => -500, now: DateTime.add(@now, 10)})
    assert %{setpoint_w: -500} = Control.tick(c.control)
    c.set.(%{"soc" => 98, now: DateTime.add(@now, 12)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
  end

  test "inconsistent feedback cannot ramp discharge up and times out to zero", c do
    assert %{setpoint_w: 725} = Control.tick(c.control)
    # Both meters are updating, but the inverter never reached its target.
    for sec <- [2, 8, 14] do
      c.set.(%{"p1" => 1900, "discharge" => 100, now: DateTime.add(@now, sec)})
      assert %{setpoint_w: 725} = Control.tick(c.control)
    end

    c.set.(%{now: DateTime.add(@now, 16)})
    assert %{setpoint_w: 0} = Control.tick(c.control)
    assert_received {:write, _, %{"setpoint_w" => 0}}
  end

  test "extra ticks ignore paused devices and cannot run a replacement adapter", c do
    Control.pause(c.control, "battery")
    send(c.control, {:sbse_tick, System.monotonic_time(:millisecond) + 1500})
    _ = :sys.get_state(c.control)
    refute_received {:write, _, _}

    Control.resume(c.control, "battery")
    [grid, battery] = c.config["payload"]["assets"]
    other = Map.delete(battery, "adapter")
    Store.put(c.store, :config, put_in(c.config, ["payload", "assets"], [grid, other]))
    plan(c.store, %{"allow_grid_charge" => true})
    send(c.control, {:sbse_tick, System.monotonic_time(:millisecond) + 1500})
    _ = :sys.get_state(c.control)
    refute_received {:write, _, _}
  end

  test "a planned sale is not curtailed by export but stops on disconnect", c do
    plan(c.store, %{"discharge_w" => 1000})
    assert %{setpoint_w: 1000} = Control.tick(c.control)
    c.set.(%{"p1" => -950, "discharge" => 1000, now: DateTime.add(@now, 2)})
    assert %{mode: "discharge", setpoint_w: 1000} = Control.tick(c.control)
    Status.update(c.status, %{connection: :disconnected})
    assert %{edge_mode: :fallback, setpoint_w: 0} = Control.tick(c.control)
  end

  test "planned charging respects grid headroom, slot and SOC; disconnect overrides the cached plan",
       c do
    plan(c.store, %{"allow_grid_charge" => true, "soc_target_pct" => 80, "max_charge_w" => 2000})
    assert %{setpoint_w: -2000} = Control.tick(c.control)
    assert_received {:write, "script.opgewekt_sbse_charge", %{"setpoint_w" => -2000}}
    c.set.(%{"p1" => 5000, "charge" => 2000})
    assert %{setpoint_w: -798} = Control.tick(c.control)
    c.set.(%{"p1" => 5900})
    assert %{reason: "peak_guard", setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{"p1" => 800, "charge" => 0, "soc" => 80, now: DateTime.add(@now, 70)})
    assert %{mode: "normal", setpoint_w: 725} = Control.tick(c.control)
    c.set.(%{"soc" => 50})
    assert %{mode: "charge"} = Control.tick(c.control)
    Status.update(c.status, %{connection: :disconnected})
    assert %{edge_mode: :fallback, setpoint_w: 0} = Control.tick(c.control)
  end

  test "selling is bounded and solar charging remains possible at the discharge floor", c do
    plan(c.store, %{"discharge_w" => 6000})
    assert %{mode: "discharge", setpoint_w: 4500} = Control.tick(c.control)
    c.set.(%{"soc" => 12})
    assert %{mode: "hold_discharge", setpoint_w: 0} = Control.tick(c.control)
    c.set.(%{"p1" => -300, now: DateTime.add(@now, 8)})
    assert %{mode: "hold_discharge", setpoint_w: -300} = Control.tick(c.control)
    c.set.(%{"soc" => 99})
    plan(c.store, %{})
    assert %{mode: "hold_charge", setpoint_w: 0} = Control.tick(c.control)
  end

  test "a missing live input immediately stops even a small setpoint", c do
    for {key, i} <- Enum.with_index(~w(p1 discharge charge soc)) do
      c.set.(%{
        "p1" => 155,
        "charge" => 0,
        "discharge" => 0,
        "soc" => 50,
        now: DateTime.add(@now, 10 * i)
      })

      assert %{setpoint_w: 80} = Control.tick(c.control)
      c.set.(%{key => "unavailable"})
      assert %{edge_mode: :safe_stop, setpoint_w: 0} = Control.tick(c.control)
      assert_received {:write, "script.opgewekt_sbse_normal", %{"setpoint_w" => 0}}
    end
  end

  test "rejects a conflicting AC power mapping before commissioning or control", c do
    bad = put_in(asset(), ["entities", "power"], sensor("ac"))
    assert {:error, "invalid_sbse_mapping"} = BatteryModes.prepare(%{"asset" => bad})
    Store.put(c.store, :config, put_in(c.config, ["payload", "assets"], [bad]))
    assert Control.tick(c.control) == nil
    refute_received {:write, _, _}
  end

  test "cold start: observed ramp passes only with continued charging through 120 seconds" do
    # Replay the measured ramp. The continuation after the supervised stop is simulated.
    curve = fn
      t when t < 67 -> 0
      t when t < 70 -> 74
      t when t < 77 -> 125
      t when t < 80 -> 202
      t when t < 87 -> 283
      t when t < 90 -> 364
      t when t < 96 -> 441
      _ -> 522
    end

    assert {"passed",
            %{
              "charge_first_ms" => 68_000,
              "charge_peak_w" => 522.0,
              "charge_min_w" => 441.0,
              "charge_max_w" => 522.0
            }} =
             commission(charge: curve)

    for at <- [0, 30, 60, 90], do: assert_received({:pulse, "charge", ^at, -500})
    refute_received {:pulse, "charge", _, _}
    for at <- [0, 30], do: assert_received({:pulse, "discharge", ^at, 500})
    refute_received {:pulse, "discharge", _, _}
    assert Process.get(:total) == 600
    assert Process.get(:last_write) == {"normal", 0}
  end

  test "every charge sample from 90 s through 120 s must exceed 100 W" do
    assert {"passed", _} = commission(charge: fn t -> if t < 90, do: 0, else: 101 end)

    for bad <- [90, 104, 120] do
      assert {"failed", %{"reason" => "charge_not_sustained"}} =
               commission(charge: fn t -> if t == bad, do: 100, else: 500 end)
    end
  end

  test "never wakes: fail without continuing into discharge or retrying" do
    assert {"failed", %{"reason" => "no_charge_response", "charge_peak_w" => +0.0}} =
             commission(charge: fn _ -> 0 end)

    refute_received {:pulse, "discharge", _, _}
    assert Process.get(:last_write) == {"normal", 0}
  end

  test "safety failures during wake-up stop immediately, before the first refresh" do
    for {changes, reason} <- [
          {%{"discharge" => 10}, "opposite_direction: charge"},
          {%{"charge" => 700}, "unexpected_power: charge"},
          {%{"charge" => "unavailable"}, "missing_readings"},
          {%{"p1" => 3500}, "grid_import_risk"},
          {%{"soc" => 98}, "soc_limit"},
          {%{"p1" => :stale}, "missing_readings"}
        ] do
      assert {"failed", %{"reason" => ^reason}} =
               commission(charge: fn _ -> 0 end, fault: changes)

      assert_received {:pulse, "charge", 0, -500}
      refute_received {:pulse, "charge", _, _}
      refute_received {:pulse, "discharge", _, _}
      assert Process.get(:last_write) == {"normal", 0}
    end
  end

  test "requires a meter and respects stricter stored limits, hardware floor and discharge headroom" do
    assert {"failed", %{"reason" => "missing_grid_safety"}} = commission(meter: nil)
    refute_received {:pulse, _, _, _}
    assert {"failed", %{"reason" => "grid_import_risk"}} = commission(cap: 1500)
    refute_received {:pulse, "charge", _, _}
    assert {"failed", %{"reason" => "soc_limit"}} = commission(soc: 12)
    assert {"failed", %{"reason" => "grid_export_risk"}} = commission(grid: 300)
    refute_received {:pulse, "discharge", _, _}
  end

  test "a failed charge refresh stops immediately and does not retry" do
    assert {"failed", %{"reason" => "activate_failed: script.opgewekt_sbse_charge"}} =
             commission(fail_refresh: true)

    assert_received {:pulse, "charge", 0, -500}
    assert_received {:pulse, "charge", 30, -500}
    refute_received {:pulse, "charge", _, _}
    assert Process.get(:last_write) == {"normal", 0}
  end

  test "combined P1 readings in kW guard the pulse in watts" do
    meter = %{
      "entity_ids" => ["sensor.import", "sensor.export"],
      "operation" => "subtract",
      "scale" => 1000,
      "direction" => "read",
      "unit" => "kW"
    }

    assert {"passed", _} = commission(meter: meter)
    assert {"failed", %{"reason" => "grid_import_risk"}} = commission(meter: meter, grid: 3500)
  end

  test "a pending recovery blocks runtime control even with no in-memory pause", c do
    Store.put(c.store, :test_restore, %{"test_type" => "battery_modes", "asset_id" => "battery"})
    Control.tick(c.control)
    refute_received {:write, _, _}
    assert Store.get(c.store, :restore) == nil
    Store.put(c.store, :test_restore, nil)
    Control.tick(c.control)
    assert_received {:write, _, %{"setpoint_w" => 725}}
  end

  test "loss of template heartbeat aborts the pulse without falling back to cached zeros" do
    assert {"failed", %{"reason" => "missing_readings", "idle_verified" => true}} =
             commission(lost: true)

    assert_received {:pulse, "charge", 0, -500}
    refute_received {:pulse, "charge", _, _}
    refute_received {:pulse, "discharge", _, _}
    assert Process.get(:last_write) == {"normal", 0}
  end

  test "no write on stale preflight power reports" do
    assert {"failed", %{"reason" => "missing_power_reports"}} = commission(stale_start: true)
    refute_received {:pulse, _, _, _}
  end

  test "neither normal nor recovery accepts repeated cached zeros on one leg" do
    assert {"failed", %{"reason" => "idle_unconfirmed"}} = commission(frozen: "discharge")
    refute_received {:pulse, "charge", _, _}
  end

  test "an unsuccessful stop cannot pass even if the battery followed the charge pulse" do
    assert {"failed", %{"reason" => "idle_unconfirmed"}} = commission(stuck: true)
    assert Process.get(:last_write) == {"normal", 0}
    refute_received {:pulse, "discharge", _, _}
  end

  test "other adapters still judge at 20 seconds and finish each step at 60 seconds" do
    for {delay, verdict} <- [{20, "passed"}, {22, "failed"}] do
      assert {^verdict, _} =
               commission(generic: true, charge: fn t -> if t < delay, do: 0, else: 500 end)

      assert Process.get(:total) == 540
    end
  end

  defp commission(options) do
    Process.put(:total, 0)
    utc = fn -> DateTime.add(@now, Process.get(:total)) end
    Process.put(:charged, false)
    charge = Keyword.get(options, :charge, fn _ -> 500 end)
    battery = if options[:generic], do: Map.delete(asset(), "adapter"), else: asset()

    run = %{
      "asset" => battery,
      "sbse_safety" => %{
        "grid_power" => Keyword.get(options, :meter, sensor("p1")),
        "max_grid_import_w" => 4000,
        "min_soc_pct" => 10
      }
    }

    state = fn "sensor." <> id ->
      t = Process.get(:elapsed, 0)
      mode = Process.get(:mode)

      w =
        cond do
          mode == "charge" -> charge.(t)
          options[:stuck] && Process.get(:charged) -> 500
          mode == "discharge" -> -490
          true -> 0
        end

      readings = %{
        "charge" => max(0, w),
        "discharge" => max(0, -w),
        "soc" => options[:soc] || 50,
        "import" => ((options[:grid] || 1200) + w) / 1000,
        "export" => 0,
        "p1" => (options[:grid] || 1200) + w
      }

      fault = if mode == "charge" and t >= 10, do: options[:fault] || %{}, else: %{}

      at =
        cond do
          options[:stale_start] || fault[id] == :stale -> DateTime.add(utc.(), -16)
          options[:frozen] == id -> @now
          true -> utc.()
        end

      value = if fault[id] == :stale, do: readings[id], else: Map.get(fault, id, readings[id])

      %{
        "state" => to_string(value),
        "last_updated" => DateTime.to_iso8601(at),
        "attributes" => %{"unit_of_measurement" => "kW"}
      }
    end

    BatteryModes.run(run,
      log: fn
        "Battery mode " <> mode ->
          if options[:generic], do: Process.put(:mode, mode)
          Process.put(:elapsed, 0)

        _ ->
          :ok
      end,
      activate: fn _ -> :ok end,
      activate_with: fn "script.opgewekt_sbse_" <> mode, %{"setpoint_w" => w} ->
        Process.put(:mode, mode)
        if mode == "charge", do: Process.put(:charged, true)
        Process.put(:last_write, {mode, w})
        send(self(), {:pulse, mode, Process.get(:elapsed), w})

        if options[:fail_refresh] && mode == "charge" && Process.get(:elapsed) == 30,
          do: {:error, :timeout},
          else: :ok
      end,
      utc_now: utc,
      clock: fn -> Process.get(:total) * 1000 end,
      sleep: fn ms ->
        for key <- [:elapsed, :total], do: Process.put(key, Process.get(key) + div(ms, 1000))
      end,
      cap_w: options[:cap],
      available?: fn -> true end,
      state_fun: fn
        id when id in ["sensor.charge", "sensor.discharge"] ->
          flunk("unexpected cached power fallback")

        id ->
          state.(id)
      end,
      battery_reports: fn _ ->
        if options[:lost] && Process.get(:mode) == "charge" && Process.get(:elapsed) >= 10 do
          %{}
        else
          Map.new(~w(sensor.charge sensor.discharge), fn id ->
            value = state.(id)
            report = Map.put(value, "last_reported", value["last_updated"])

            updated =
              if value["state"] == "0",
                do: DateTime.to_iso8601(DateTime.add(@now, -3600)),
                else: value["last_updated"]

            {id, Map.put(report, "last_updated", updated)}
          end)
        end
      end,
      soc: fn -> {:ok, 50} end,
      power: fn ->
        case Process.get(:mode) do
          "charge" -> {:ok, charge.(Process.get(:elapsed))}
          "discharge" -> {:ok, -490}
          _ -> {:ok, 0}
        end
      end
    )
  end
end
