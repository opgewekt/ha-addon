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

  @switch %{"entity_id" => "switch.charge", "direction" => "write"}

  defp with_switch(run \\ @run),
    do: put_in(run, ["asset", "entities", "charge_switch"], @switch)

  # A car that follows its limit after two readings (or never); one that
  # isn't charging draws nothing and, when `starts?`, starts once switched on
  defp car(status, follows?, starts? \\ true) do
    charging? = status == "charging"

    {:ok, car} =
      Agent.start_link(fn ->
        %{limit: 16, actual: if(charging?, do: 16, else: 0), status: status, reads: 0}
      end)

    test_pid = self()

    state_fun = fn
      "number.limit" ->
        %{"state" => to_string(Agent.get(car, & &1.limit))}

      "sensor.status" ->
        %{"state" => Agent.get(car, & &1.status)}

      "sensor.current" ->
        Agent.get_and_update(car, fn c ->
          c = %{c | reads: c.reads + 1}
          actual = if follows? and c.reads >= 2 and c.actual > 0, do: c.limit, else: c.actual
          {%{"state" => to_string(actual)}, c}
        end)
    end

    set_number = fn "number.limit", value ->
      send(test_pid, {:set, value})
      Agent.update(car, &%{&1 | limit: value})
    end

    switch = fn "switch.charge", on? ->
      send(test_pid, {:switch, on?})

      Agent.update(car, fn c ->
        cond do
          on? and starts? -> %{c | status: "charging", actual: c.limit, reads: 0}
          on? -> c
          true -> %{c | status: "stopped", actual: 0}
        end
      end)
    end

    [
      state_fun: state_fun,
      set_number: set_number,
      switch: switch,
      sleep: fn _ -> :ok end,
      wait_ms: 60_000,
      sample_ms: 5_000
    ]
  end

  test "sets the minimum, sees the car follow, sets the original back" do
    assert {"passed",
            %{"test_a" => 5, "observed_a" => 5.0, "original_a" => 16.0, "started" => false}} =
             EvCurrentLimit.run(with_switch(), car("charging", true))

    assert_received {:set, 5}
    assert_received {:set, 16}
    refute_received {:switch, _}
  end

  test "uses the combined current when checking the test setpoint" do
    mapping = %{
      "direction" => "read",
      "entity_ids" => ["sensor.a", "sensor.b"],
      "operation" => "add",
      "unit" => "mA",
      "scale" => 0.001
    }

    run = put_in(@run, ["asset", "entities", "current"], mapping)
    opts = car("charging", true)

    state = fn
      id when id in ["sensor.a", "sensor.b"] ->
        %{"state" => "2500", "attributes" => %{"unit_of_measurement" => "mA"}}

      id ->
        opts[:state_fun].(id)
    end

    assert {"passed", %{"observed_a" => 5.0}} =
             EvCurrentLimit.run(run, Keyword.put(opts, :state_fun, state))

    assert_received {:set, 16}
  end

  test "fails when the car doesn't follow, and still sets the original back" do
    assert {"failed", %{"reason" => "not_followed", "observed_a" => 16.0}} =
             EvCurrentLimit.run(@run, car("charging", false))

    assert_received {:set, 5}
    assert_received {:set, 16}
  end

  test "starts a plugged-in car that doesn't charge, and stops it again afterwards" do
    assert {"passed", %{"started" => true, "observed_a" => 5.0}} =
             EvCurrentLimit.run(with_switch(), car("stopped", true))

    assert_received {:switch, true}
    assert_received {:set, 5}
    assert_received {:set, 16}
    assert_received {:switch, false}
  end

  test "a car that won't start: stopped again, the current untouched" do
    assert {"failed", %{"reason" => "would_not_start", "status" => "stopped"}} =
             EvCurrentLimit.run(with_switch(), car("stopped", true, false))

    assert_received {:switch, true}
    assert_received {:switch, false}
    refute_received {:set, _}
  end

  test "without a switch it needs a charging car, and changes nothing otherwise" do
    assert {"failed", %{"reason" => "not_charging", "status" => "stopped"}} =
             EvCurrentLimit.run(@run, car("stopped", true))

    refute_received {:set, _}
  end

  test "an unplugged or full car isn't started" do
    assert {"failed", %{"reason" => "not_plugged", "status" => "disconnected"}} =
             EvCurrentLimit.run(with_switch(), car("disconnected", true))

    assert {"failed", %{"reason" => "car_full"}} =
             EvCurrentLimit.run(with_switch(), car("Complete", true))

    refute_received {:switch, _}
    refute_received {:set, _}
  end

  test "a status the box doesn't know leaves it to the current" do
    opts = car("charging", true)
    {:ok, status} = Agent.start_link(fn -> "C2" end)

    state_fun = fn
      "sensor.status" -> %{"state" => Agent.get(status, & &1)}
      entity -> opts[:state_fun].(entity)
    end

    assert {"passed", %{"started" => false}} =
             EvCurrentLimit.run(@run, Keyword.put(opts, :state_fun, state_fun))
  end

  test "which switch the test will turn on" do
    stopped = car("stopped", true)[:state_fun]
    charging = car("charging", true)[:state_fun]

    assert EvCurrentLimit.start_switch(with_switch(), stopped) == "switch.charge"
    assert EvCurrentLimit.start_switch(with_switch(), charging) == nil
    assert EvCurrentLimit.start_switch(@run, stopped) == nil
  end
end
