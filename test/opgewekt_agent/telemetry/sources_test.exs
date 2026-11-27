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

  test "samples the numeric read roles of the active devices" do
    assert [
             %{asset_id: "p1", asset: "P1", metric: "energy_import_total", every_s: 60},
             %{asset_id: "p1", metric: "power", every_s: 10},
             %{asset_id: "pv", asset: "pv", metric: "power", every_s: 10}
           ] = Sources.from_config(@config)

    assert Sources.from_config(nil) == []
    assert Sources.from_config(%{"payload" => %{"schema" => 1}}) == []
  end

  test "slots are whole 10 seconds; counters only on the minute" do
    assert Sources.slot(~U[2026-11-27 14:00:09.600Z]) == Sources.slot(~U[2026-11-27 14:00:10Z])
    assert Sources.slot(~U[2026-11-27 13:59:59.900Z]) |> Sources.minute?()

    sources = Sources.from_config(@config)
    minute = Sources.slot(~U[2026-11-27 14:00:00Z])
    assert length(Sources.due(sources, minute)) == 3
    assert length(Sources.due(sources, minute + 10)) == 2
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
