defmodule OpgewektAgent.Telemetry.SourcesTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Telemetry.Sources

  @config %{
    "version" => 2,
    "payload" => %{
      "assets" => [
        %{
          "id" => "p1",
          "name" => "P1",
          "kind" => "grid_meter",
          "entities" => %{
            "power" => %{"entity_id" => "sensor.p1_power", "direction" => "read", "scale" => 1.0},
            "energy_import_total" => %{
              "entity_id" => "sensor.p1_import",
              "direction" => "read",
              "scale" => 1000.0
            }
          }
        },
        %{
          "id" => "pv",
          "kind" => "pv",
          "entities" => %{
            "power" => %{"entity_id" => "sensor.pv", "direction" => "read", "invert" => true},
            "export_limit" => %{"entity_id" => "number.limit", "direction" => "write"},
            "status" => %{"entity_id" => "sensor.pv_status", "direction" => "read"}
          }
        }
      ]
    }
  }

  test "combined readings scale after arithmetic and never substitute zero" do
    pair = %{
      "direction" => "read",
      "entity_ids" => ["sensor.a", "sensor.b"],
      "scale" => 1000,
      "unit" => "kW"
    }

    entities = %{
      "power" => Map.put(pair, "operation", "subtract"),
      "energy_import_total" => Map.merge(pair, %{"operation" => "add", "invert" => true})
    }

    asset = %{"id" => "p1", "kind" => "grid_meter", "entities" => entities}
    sources = Sources.from_config(%{"payload" => %{"assets" => [asset]}})

    state = fn number, unit ->
      %{"state" => number, "attributes" => %{"unit_of_measurement" => unit}}
    end

    states = %{"sensor.a" => state.("0.5", "kW"), "sensor.b" => state.("2", "kW")}
    assert [%{"value" => -1500.0}] = Sources.live(sources, &states[&1])

    assert {[%{"value" => -2500.0}, %{"value" => -1500.0}], _} =
             Sources.read(sources, 0, &states[&1])

    for id <- Map.keys(states),
        missing <- [nil, state.("unavailable", "kW"), state.("100", "W"), state.("bad", "kW")] do
      partial = Map.put(states, id, missing)
      assert {[], _} = Sources.read(sources, 0, &partial[&1])
      assert [] = Sources.live(sources, &partial[&1])
    end
  end

  test "live and sampled charger power follow the local plug, not the car at another site" do
    power = %{"direction" => "read", "entity_id" => "sensor.car", "scale" => 1000}
    plug = %{"direction" => "read", "entity_id" => "binary_sensor.plug"}
    entities = %{"power" => power, "power_l1" => power}
    charger = %{"id" => "ev", "kind" => "ev_charger", "entities" => entities}
    sources = fn asset -> Sources.from_config(%{"payload" => %{"assets" => [asset]}}) end
    mapped = sources.(put_in(charger, ["entities", "connected"], plug))
    car = %{"sensor.car" => %{"state" => "7.4"}}

    for {status, expected} <- [
          {"off", [0.0, 0.0]},
          {"disconnected", [0.0, 0.0]},
          {"on", [7400.0, 7400.0]},
          {"unknown", []},
          {"unavailable", []},
          {nil, []}
        ] do
      states = Map.put(car, "binary_sensor.plug", status && %{"state" => status})
      {samples, _} = Sources.read(mapped, 0, &states[&1])
      assert Enum.map(samples, & &1["value"]) == expected
      assert Enum.map(Sources.live(mapped, &states[&1]), & &1["value"]) == expected
    end

    assert [%{"value" => 7400.0}, %{"value" => 7400.0}] =
             Sources.live(sources.(charger), &car[&1])
  end

  test "samples the numeric read roles of the active devices" do
    assert [
             %{asset_id: "p1", asset: "P1", metric: "energy_import_total", every_s: 60},
             %{asset_id: "p1", metric: "power", every_s: 10},
             %{asset_id: "pv", asset: "pv", metric: "power", every_s: 10}
           ] = Sources.from_config(@config)

    assert Sources.from_config(nil) == []
    assert Sources.from_config(%{"payload" => %{"schema" => 1}}) == []
  end

  test "a battery's state of health every minute, not in the live readings" do
    config =
      put_in(@config, ["payload", "assets"], [
        %{
          "id" => "bat",
          "kind" => "battery",
          "entities" => %{
            "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"},
            "state_of_health" => %{"entity_id" => "sensor.capacity", "direction" => "read"}
          }
        }
      ])

    sources = Sources.from_config(config)

    assert [%{metric: "soc", every_s: 60}, %{metric: "state_of_health", every_s: 60}] =
             sources

    states = %{"sensor.soc" => %{"state" => "63"}, "sensor.capacity" => %{"state" => "91.5"}}
    assert [%{"metric" => "soc"}] = Sources.live(sources, &states[&1])
  end

  test "slots are whole 10 seconds; counters only on the minute" do
    assert Sources.slot(~U[2026-11-27 14:00:09.600Z]) == Sources.slot(~U[2026-11-27 14:00:10Z])
    assert Sources.slot(~U[2026-11-27 13:59:59.900Z]) |> Sources.minute?()

    sources = Sources.from_config(@config)
    minute = Sources.slot(~U[2026-11-27 14:00:00Z])
    assert length(Sources.due(sources, minute)) == 3
    assert length(Sources.due(sources, minute + 10)) == 2
  end

  test "live readings: power and soc with the device's kind, nothing missing" do
    config =
      put_in(@config, ["payload", "assets"], [
        %{
          "id" => "p1",
          "kind" => "grid_meter",
          "entities" => %{
            "power" => %{"entity_id" => "sensor.p1_power", "direction" => "read"},
            "energy_import_total" => %{"entity_id" => "sensor.p1_import", "direction" => "read"}
          }
        },
        %{
          "id" => "pv",
          "kind" => "pv",
          "entities" => %{
            "power" => %{"entity_id" => "sensor.pv", "direction" => "read", "scale" => 1000.0}
          }
        },
        %{
          "id" => "bat",
          "kind" => "battery",
          "entities" => %{"soc" => %{"entity_id" => "sensor.soc", "direction" => "read"}}
        }
      ])

    states = %{
      "sensor.p1_power" => %{"state" => "-512"},
      "sensor.p1_import" => %{"state" => "33478.09"},
      "sensor.pv" => %{"state" => "2.38"},
      "sensor.soc" => %{"state" => "unavailable"}
    }

    assert Sources.live(Sources.from_config(config), &states[&1]) == [
             %{
               "asset_id" => "p1",
               "kind" => "grid_meter",
               "metric" => "power",
               "value" => -512.0
             },
             %{"asset_id" => "pv", "kind" => "pv", "metric" => "power", "value" => 2380.0}
           ]
  end

  test "a battery with separate charge and discharge sensors gets one signed power" do
    config = %{
      "payload" => %{
        "assets" => [
          %{
            "id" => "bat",
            "kind" => "battery",
            "entities" => %{
              "power_charge" => %{"entity_id" => "sensor.charge", "direction" => "read"},
              "power_discharge" => %{"entity_id" => "sensor.discharge", "direction" => "read"},
              "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"}
            }
          }
        ]
      }
    }

    sources = Sources.from_config(config)
    assert Enum.map(sources, &{&1.metric, &1.every_s}) == [{"soc", 60}, {"power", 10}]

    states = %{
      "sensor.charge" => %{"state" => "0"},
      "sensor.discharge" => %{"state" => "212"},
      "sensor.soc" => %{"state" => "67"}
    }

    assert [
             %{"metric" => "soc", "value" => 67.0},
             %{"metric" => "power", "kind" => "battery", "value" => -212.0}
           ] = Sources.live(sources, &states[&1])

    # One part missing: no power
    states = Map.put(states, "sensor.charge", %{"state" => "unavailable"})
    assert [%{"metric" => "soc"}] = Sources.live(sources, &states[&1])
  end

  test "reads converted values; missing states give no sample" do
    states = %{
      "sensor.p1_power" => %{"state" => "250"},
      "sensor.p1_import" => %{"state" => "33478.09"},
      "sensor.pv" => %{"state" => "unavailable"}
    }

    slot = Sources.slot(~U[2026-11-27 14:00:00Z])
    {samples, seen} = Sources.read(Sources.from_config(@config), slot, &states[&1])

    assert [
             %{
               "metric" => "energy_import_total",
               "asset_id" => "p1",
               "ts" => "2026-11-27T14:00:00Z",
               "value" => import
             },
             %{
               "metric" => "power",
               "asset_id" => "p1",
               "ts" => "2026-11-27T14:00:00Z",
               "value" => 250.0
             }
           ] = samples

    assert_in_delta import, 33_478_090.0, 0.01

    assert Enum.map(seen, fn {source, result} -> {source.asset_id, result} end) ==
             [{"p1", :ok}, {"p1", :ok}, {"pv", :missing}]
  end
end
