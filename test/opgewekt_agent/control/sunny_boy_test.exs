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

  test "commissioning allows a slow wake-up only on Sunny Boy and judges every sample from 40 s" do
    assert {"passed", %{"charge_min_w" => 522}} = delayed_charge(asset(), 23_000)
    assert_received {:charge_at, 0}
    assert_received {:charge_at, 30_000}
    refute_received {:charge_at, _}
    assert Process.get(:elapsed) == 60_000

    assert {"passed", _} = delayed_charge(asset(), 40_000)

    # A single idle reading at 40 s still fails, even if all later readings pass.
    assert {"failed", %{"reason" => "mode_not_followed: charge"}} =
             delayed_charge(asset(), 40_001)

    other = Map.delete(asset(), "adapter")
    assert {"passed", _} = delayed_charge(other, 20_000)
    assert {"failed", %{"charge" => "failed"}} = delayed_charge(other, 23_000)
  end

  defp delayed_charge(battery, delay_ms) do
    activate = fn entity ->
      if entity == "script.opgewekt_sbse_charge",
        do: send(self(), {:charge_at, Process.get(:elapsed)})

      :ok
    end

    BatteryModes.run(%{"asset" => battery},
      log: fn "Battery mode " <> mode ->
        Process.put(:mode, mode)
        Process.put(:elapsed, 0)
      end,
      activate: activate,
      activate_with: fn entity, _ -> activate.(entity) end,
      sleep: fn ms -> Process.put(:elapsed, Process.get(:elapsed) + ms) end,
      soc: fn -> {:ok, 50} end,
      power: fn ->
        case Process.get(:mode) do
          "charge" -> {:ok, if(Process.get(:elapsed) >= delay_ms, do: 522, else: 0)}
          "discharge" -> {:ok, -490}
          _ -> {:ok, 0}
        end
      end
    )
  end

  test "commissioning asks for signed test pulses, restores idle and refuses low SOC" do
    run = %{"asset" => asset()}

    opts = [
      step_ms: 60,
      settle_ms: 10,
      sample_ms: 10,
      keepalive_ms: 30,
      sleep: fn _ -> :ok end,
      soc: fn -> {:ok, 50} end,
      power: fn -> {:ok, -Process.get(:watts)} end,
      activate_with: fn id, %{"setpoint_w" => w} ->
        Process.put(:watts, w)
        send(self(), {id, w})
        :ok
      end,
      activate: fn id ->
        send(self(), {:restore, id})
        :ok
      end
    ]

    assert {"passed", _} = BatteryModes.run(run, opts)
    assert_received {"script.opgewekt_sbse_charge", -500}
    for _ <- 1..2, do: assert_received({"script.opgewekt_sbse_discharge", 500})
    assert_received {:restore, "script.opgewekt_sbse_normal"}
    assert {"failed", _} = BatteryModes.run(run, Keyword.put(opts, :soc, fn -> {:ok, 12} end))
    refute_received {"script.opgewekt_sbse_discharge", 500}
    assert_received {:restore, "script.opgewekt_sbse_normal"}
  end
end
