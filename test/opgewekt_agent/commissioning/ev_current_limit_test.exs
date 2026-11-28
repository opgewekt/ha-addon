defmodule OpgewektAgent.Commissioning.EvCurrentLimitTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Commissioning.EvCurrentLimit

  @run %{
    "test_id" => "t1",
    "test_type" => "ev_current_limit",
    "asset" => %{
      "kind" => "ev_charger",
      "specs" => %{"min_current_a" => 5, "max_current_a" => 16, "phases" => 3},
      "entities" => %{
        "current_limit" => %{"entity_id" => "number.limit", "direction" => "write"},
        "current" => %{"entity_id" => "sensor.current", "direction" => "read"},
        "status" => %{"entity_id" => "sensor.status", "direction" => "read"}
      }
    }
  }

  # A car that follows its limit after `lag` readings, or never
  defp car(status, follows?) do
    {:ok, car} = Agent.start_link(fn -> %{limit: 16, actual: 16, status: status, reads: 0} end)
    test_pid = self()

    state_fun = fn
      "number.limit" ->
        %{"state" => to_string(Agent.get(car, & &1.limit))}

      "sensor.status" ->
        %{"state" => Agent.get(car, & &1.status)}

      "sensor.current" ->
        Agent.get_and_update(car, fn c ->
          c = %{c | reads: c.reads + 1}
          actual = if follows? and c.reads >= 2, do: c.limit, else: c.actual
          {%{"state" => to_string(actual)}, c}
        end)
    end

    set_number = fn "number.limit", value ->
      send(test_pid, {:set, value})
      Agent.update(car, &%{&1 | limit: value})
    end

    [
      state_fun: state_fun,
      set_number: set_number,
      sleep: fn _ -> :ok end,
      wait_ms: 60_000,
      sample_ms: 5_000
    ]
  end

  test "sets the minimum, sees the car follow, sets the original back" do
    assert {"passed", %{"test_a" => 5, "observed_a" => 5.0, "original_a" => 16.0}} =
             EvCurrentLimit.run(@run, car("charging", true))

    assert_received {:set, 5}
    assert_received {:set, 16}
  end

  test "fails when the car doesn't follow, and still sets the original back" do
    assert {"failed", %{"reason" => "not_followed", "observed_a" => 16.0}} =
             EvCurrentLimit.run(@run, car("charging", false))

    assert_received {:set, 5}
    assert_received {:set, 16}
  end

  test "needs a charging car, and changes nothing otherwise" do
    assert {"failed", %{"reason" => "not_charging"}} =
             EvCurrentLimit.run(@run, car("stopped", true))

    refute_received {:set, _}
  end
end
