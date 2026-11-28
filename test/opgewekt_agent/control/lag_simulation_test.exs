defmodule OpgewektAgent.Control.LagSimulationTest do
  @moduledoc """
  The trial house's situation of 28 Nov: the car charging (3.45 kW) plus
  the house (1.2 kW) under a 4 kW cap, an inverter that switches modes 15 s
  after the command, a battery reading that lags 12 s behind the P1 meter.
  The loop must stay calm and keep every quarter hour under the cap.
  """
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Control, Store}

  @moduletag :tmp_dir

  @t0 ~U[2026-11-28 21:00:00Z]
  @load_w 4_650

  defp config do
    %{
      "version" => 1,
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
            "passed_tests" => ["battery_modes"],
            "entities" => %{
              "power_charge" => %{"entity_id" => "sensor.charge", "direction" => "read"},
              "power_discharge" => %{"entity_id" => "sensor.discharge", "direction" => "read"},
              "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"},
              "mode_normal" => %{"entity_id" => "script.normal", "direction" => "write"},
              "mode_hold_discharge" => %{
                "entity_id" => "script.hold_discharge",
                "direction" => "write"
              },
              "mode_charge" => %{"entity_id" => "script.charge", "direction" => "write"}
            }
          }
        ]
      }
    }
  end

  defp plan(battery) do
    slots =
      for q <- 0..7,
          do: %{
            "t" => @t0 |> DateTime.add(q * 900) |> DateTime.to_iso8601(),
            "battery" => battery
          }

    %{"version" => 1, "expires_at" => "2026-11-28T23:00:00Z", "slots" => slots}
  end

  # The inverter: the commanded mode takes effect 15 s later
  defp battery_w("normal", load), do: -load
  defp battery_w("charge", _load), do: 2_650
  defp battery_w(_hold, _load), do: 0

  defp simulate(%{tmp_dir: dir}, battery_targets, minutes) do
    {:ok, store} = Store.start_link(data_dir: dir, name: nil)
    :ok = Store.put(store, :config, config())
    :ok = Store.put(store, :plan, plan(battery_targets))

    {:ok, sim} =
      Agent.start_link(fn ->
        %{now: @t0, commands: [{@t0, "normal"}], history: [{@t0, battery_w("normal", @load_w)}]}
      end)

    mode_at = fn s, t ->
      s.commands
      |> Enum.filter(fn {at, _} -> DateTime.diff(t, at) >= 15 end)
      |> List.last()
      |> case do
        nil -> "normal"
        {_, mode} -> mode
      end
    end

    battery_at = fn s, t -> battery_w(mode_at.(s, t), @load_w) end

    state_fun = fn entity ->
      Agent.get(sim, fn s ->
        lagged = battery_at.(s, DateTime.add(s.now, -12))

        case entity do
          "sensor.p1" -> %{"state" => to_string(@load_w + battery_at.(s, s.now))}
          "sensor.charge" -> %{"state" => to_string(max(lagged, 0))}
          "sensor.discharge" -> %{"state" => to_string(max(-lagged, 0))}
          "sensor.soc" -> %{"state" => "60"}
          _ -> nil
        end
      end)
    end

    activate = fn "script." <> mode ->
      Agent.update(sim, fn s -> %{s | commands: s.commands ++ [{s.now, mode}]} end)
    end

    {:ok, control} =
      Control.start_link(
        control: "on",
        store: store,
        events: nil,
        status: nil,
        state_fun: state_fun,
        available_fun: fn -> true end,
        activate: activate,
        clock: fn -> Agent.get(sim, & &1.now) end,
        auto: false,
        name: nil
      )

    # Every 10 s for `minutes`, integrating the real grid import
    imports =
      for step <- 0..(minutes * 6 - 1) do
        Control.tick(control)
        {now, grid} = Agent.get(sim, fn s -> {s.now, @load_w + battery_at.(s, s.now)} end)
        Agent.update(sim, &%{&1 | now: DateTime.add(&1.now, 10)})
        {div(step, 90), now, max(grid, 0) * 10 / 3600}
      end

    quarters =
      imports
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 2))
      |> Enum.map(fn {_q, wh} -> Enum.sum(wh) * 4 end)

    commands = Agent.get(sim, & &1.commands) |> tl()
    changes = commands |> Enum.map(&elem(&1, 1)) |> Enum.dedup() |> length()
    {quarters, commands, changes}
  end

  test "the plan says charge while the car charges: never charging, every quarter under the cap",
       c do
    {quarters, commands, changes} =
      simulate(
        c,
        %{"allow_grid_charge" => true, "soc_target_pct" => 90.0, "max_discharge_w" => 0.0},
        60
      )

    refute Enum.any?(commands, fn {_at, mode} -> mode == "charge" end),
           "charged from the grid: #{inspect(commands)}"

    assert Enum.all?(quarters, &(&1 <= 4_000)), "quarter averages #{inspect(quarters)}"
    # Hold most of each quarter, normal just long enough: a few changes per quarter at most
    assert changes <= 4 * 4, "#{changes} mode changes in an hour"
  end

  test "a partial discharge: calm, every quarter under the cap, the battery mostly holding", c do
    {quarters, _commands, changes} = simulate(c, %{"max_discharge_w" => 650.0}, 60)

    assert Enum.all?(quarters, &(&1 <= 4_000)), "quarter averages #{inspect(quarters)}"
    # The battery delivers only what's needed: the quarters stay near the cap
    assert Enum.all?(Enum.drop(quarters, 1), &(&1 >= 3_000)),
           "quarter averages #{inspect(quarters)}"

    assert changes <= 4 * 4, "#{changes} mode changes in an hour"
  end
end
