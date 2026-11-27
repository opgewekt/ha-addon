defmodule OpgewektAgent.TelemetryTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Events, Store, Telemetry}

  @moduletag :tmp_dir

  @config %{
    "version" => 1,
    "payload" => %{
      "assets" => [
        %{
          "id" => "p1",
          "name" => "P1",
          "entities" => %{
            "power" => %{"entity_id" => "sensor.p1_power", "direction" => "read"},
            "energy_import_total" => %{
              "entity_id" => "sensor.p1_import",
              "direction" => "read",
              "scale" => 1000.0
            }
          }
        }
      ]
    }
  }

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, data_dir: dir, name: nil})
    :ok = Store.put(store, :config, @config)
    events = start_supervised!({Events, store: store, name: nil, notify: nil, started: false})

    # Home Assistant, played by the test: states and availability
    ha = start_supervised!({Agent, fn -> %{available: true, states: %{}} end})
    set_states = fn states -> Agent.update(ha, &%{&1 | states: states}) end
    set_available = fn available -> Agent.update(ha, &%{&1 | available: available}) end

    start = fn id ->
      start_supervised!(
        {Telemetry,
         data_dir: dir,
         store: store,
         events: events,
         status: nil,
         notify: self(),
         auto: false,
         name: nil,
         state_fun: fn id -> Agent.get(ha, & &1.states[id]) end,
         available_fun: fn -> Agent.get(ha, & &1.available) end},
        id: id
      )
    end

    %{
      store: store,
      events: events,
      start: start,
      set_states: set_states,
      set_available: set_available
    }
  end

  defp at(seconds), do: DateTime.add(~U[2026-11-27 14:00:00Z], seconds)

  defp minute(telemetry, from) do
    for s <- 10..60//10, do: Telemetry.tick(telemetry, at(from + s))
  end

  defp kinds(events), do: events |> Events.checkout(100) |> Enum.map(& &1["kind"])

  test "samples power every 10 s and counters every minute, then offers a batch", c do
    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "-120"},
      "sensor.p1_import" => %{"state" => "33478.09"}
    })

    telemetry = c.start.(make_ref())
    assert Telemetry.checkout(telemetry) == :empty

    minute(telemetry, 0)
    assert_receive {:outbox_ready, "telemetry"}

    assert {:ok, %{"batch_id" => id, "samples" => samples}} = Telemetry.checkout(telemetry)
    assert Enum.count(samples, &(&1["metric"] == "power")) == 6

    assert [%{"ts" => "2026-11-27T14:01:00Z"}] =
             Enum.filter(samples, &(&1["metric"] == "energy_import_total"))

    assert Enum.all?(samples, &(&1["asset_id"] == "p1"))

    assert Telemetry.ack(telemetry, id) == false
    assert Telemetry.count(telemetry) == 0
  end

  test "an hour offline and a restart lose nothing", c do
    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "100"},
      "sensor.p1_import" => %{"state" => "1"}
    })

    telemetry = c.start.(:first)

    # Nobody sends for an hour; the first batch is checked out but its reply is lost
    for m <- 0..59, do: minute(telemetry, m * 60)
    {:ok, %{"batch_id" => id, "samples" => first}} = Telemetry.checkout(telemetry)
    assert Telemetry.count(telemetry) == 60 * 7

    # The add-on restarts meanwhile
    stop_supervised!(:first)
    telemetry = c.start.(:second)
    assert Telemetry.count(telemetry) == 60 * 7

    # The same batch first, then the rest
    assert {:ok, %{"batch_id" => ^id, "samples" => ^first}} = Telemetry.checkout(telemetry)
    assert Telemetry.ack(telemetry, id) == false
    assert length(first) == 60 * 7
  end

  test "reports an entity missing for a minute once, and when it is back", c do
    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "100"},
      "sensor.p1_import" => %{"state" => "1"}
    })

    telemetry = c.start.(make_ref())
    Telemetry.tick(telemetry, at(0))

    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "unavailable"},
      "sensor.p1_import" => %{"state" => "1"}
    })

    for s <- [10, 20, 30, 40, 50], do: Telemetry.tick(telemetry, at(s))
    assert kinds(c.events) == []

    for s <- [60, 70, 80, 90], do: Telemetry.tick(telemetry, at(s))

    assert [
             %{
               "kind" => "entity_unavailable",
               "severity" => "warning",
               "payload" => %{
                 "asset" => "P1",
                 "role" => "power",
                 "entity_id" => "sensor.p1_power"
               }
             }
           ] = Events.checkout(c.events, 100)

    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "5"},
      "sensor.p1_import" => %{"state" => "1"}
    })

    Telemetry.tick(telemetry, at(100))
    assert kinds(c.events) == ["entity_unavailable", "entity_available"]
  end

  test "samples nothing while Home Assistant is away, and reports it after a minute", c do
    c.set_states.(%{
      "sensor.p1_power" => %{"state" => "100"},
      "sensor.p1_import" => %{"state" => "1"}
    })

    telemetry = c.start.(make_ref())
    c.set_available.(false)

    for s <- [10, 20, 30, 40, 50, 60, 70], do: Telemetry.tick(telemetry, at(s))
    assert Telemetry.count(telemetry) == 0
    assert kinds(c.events) == ["ha_unavailable"]

    c.set_available.(true)
    Telemetry.tick(telemetry, at(80))
    assert Telemetry.count(telemetry) == 1
    assert kinds(c.events) == ["ha_unavailable", "ha_available"]
  end

  test "clear empties the buffer", c do
    c.set_states.(%{"sensor.p1_power" => %{"state" => "100"}})
    telemetry = c.start.(make_ref())
    minute(telemetry, 0)
    assert :ok = Telemetry.clear(telemetry)
    assert Telemetry.checkout(telemetry) == :empty
  end
end
