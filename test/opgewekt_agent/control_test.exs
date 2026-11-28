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
         activate: fn entity ->
           send(test_pid, {:activated, entity})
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
end
