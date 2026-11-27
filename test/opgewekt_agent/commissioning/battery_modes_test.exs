defmodule OpgewektAgent.Commissioning.BatteryModesTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Commissioning.BatteryModes

  @entities %{
    "mode_normal" => %{"entity_id" => "script.opgewekt_battery_normal", "direction" => "write"},
    "mode_hold_discharge" => %{"entity_id" => "script.opgewekt_battery_hold_discharge"},
    "mode_charge" => %{"entity_id" => "script.opgewekt_battery_charge"},
    "mode_hold_charge" => %{"entity_id" => "script.opgewekt_battery_hold_charge"}
  }

  defp run(entities \\ @entities),
    do: %{"test_id" => "t1", "test_type" => "battery_modes", "asset" => %{"entities" => entities}}

  # A battery at night: the house draws 800 W, so in normal mode it
  # discharges; `follows` says which modes it obeys
  defp battery(follows \\ ~w(normal hold_discharge charge hold_charge), soc \\ 60.0) do
    {:ok, pid} = Agent.start_link(fn -> %{mode: "normal", calls: []} end)

    activate = fn "script.opgewekt_battery_" <> mode = entity ->
      Agent.update(pid, fn state ->
        mode = if mode in follows, do: mode, else: state.mode
        %{state | mode: mode, calls: state.calls ++ [entity]}
      end)
    end

    power = fn ->
      case Agent.get(pid, & &1.mode) do
        "normal" -> {:ok, -800.0}
        "hold_discharge" -> {:ok, 0.0}
        "charge" -> {:ok, 2_500.0}
        "hold_charge" -> {:ok, -800.0}
      end
    end

    opts = [
      activate: activate,
      power: power,
      soc: fn -> {:ok, soc} end,
      sleep: fn _ -> :ok end,
      step_ms: 100,
      settle_ms: 20,
      sample_ms: 10,
      keepalive_ms: 50
    ]

    {pid, opts}
  end

  defp calls(pid), do: Agent.get(pid, & &1.calls)

  test "passes when the battery follows every mode, and ends in normal" do
    {pid, opts} = battery()
    {status, result} = BatteryModes.run(run(), opts)

    assert status == "passed"

    assert %{
             "hold_discharge" => "ok",
             "charge" => "ok",
             "charge_min_w" => 2_500.0,
             "hold_charge" => "ok",
             "normal_min_w" => -800.0
           } = result

    calls = calls(pid)
    assert List.last(calls) == "script.opgewekt_battery_normal"
    # Every mode runs again halfway its step (keep-alive)
    assert Enum.count(calls, &(&1 == "script.opgewekt_battery_charge")) == 2
  end

  test "fails when the battery ignores a mode, and still ends in normal" do
    {pid, opts} = battery(~w(normal hold_discharge hold_charge))
    {status, result} = BatteryModes.run(run(), opts)

    assert status == "failed"

    assert %{
             "charge" => "failed",
             "charge_max_w" => -800.0,
             "reason" => "mode_not_followed: charge"
           } = result

    assert List.last(calls(pid)) == "script.opgewekt_battery_normal"
  end

  test "a full battery skips charging" do
    {_pid, opts} = battery(~w(normal hold_discharge charge hold_charge), 99.0)

    assert {"passed", %{"charge" => "skipped", "hold_discharge" => "ok"}} =
             BatteryModes.run(run(), opts)
  end

  test "needs a normal mode and at least one other" do
    {_pid, opts} = battery()

    assert {"failed", %{"reason" => "no_normal_mode"}} =
             BatteryModes.run(run(Map.delete(@entities, "mode_normal")), opts)

    assert {"failed", %{"reason" => "no_modes"}} =
             BatteryModes.run(run(Map.take(@entities, ["mode_normal"])), opts)
  end

  test "missing readings or a failing script fail the test, and normal still runs" do
    {pid, opts} = battery()

    assert {"failed", %{"reason" => "missing_readings"}} =
             BatteryModes.run(run(), Keyword.put(opts, :power, fn -> :missing end))

    failing = fn
      "script.opgewekt_battery_charge" -> {:error, {:service, "home_assistant_error", "Modbus"}}
      entity -> opts[:activate].(entity)
    end

    assert {"failed", %{"reason" => "activate_failed: script.opgewekt_battery_charge" <> _}} =
             BatteryModes.run(run(), Keyword.put(opts, :activate, failing))

    assert List.last(calls(pid)) == "script.opgewekt_battery_normal"
  end
end
