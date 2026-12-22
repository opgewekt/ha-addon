defmodule OpgewektAgent.HA.BatteryReportsTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA.BatteryReports
  alias OpgewektAgent.Commissioning.SunnyBoyIdle

  @entities %{
    "power_charge" => %{"entity_id" => "sensor.in"},
    "power_discharge" => %{"entity_id" => "sensor.out"}
  }
  @old "2026-12-22T12:00:00+00:00"
  @report "2026-12-22T18:00:00.123456+00:00"
  @rows [["sensor.in", "0", @report, @old], ["sensor.out", "0.0", @report, @old]]

  test "one fixed template preserves values, report times and separate change times" do
    for payload <- [@rows, JSON.encode!(@rows)] do
      reports =
        BatteryReports.read(@entities, fn cmd ->
          assert cmd["type"] == "render_template"
          assert cmd["variables"] == %{"charge" => "sensor.in", "discharge" => "sensor.out"}
          refute cmd["template"] =~ "sensor.in"
          {:ok, payload}
        end)

      assert reports["sensor.in"] == %{
               "state" => "0",
               "last_reported" => @report,
               "last_updated" => @old
             }

      assert reports["sensor.out"]["state"] == "0.0"
      assert SunnyBoyIdle.reporting?(@entities, reports, ~U[2026-12-22 18:00:15.123456Z])
      refute SunnyBoyIdle.reporting?(@entities, reports, ~U[2026-12-22 18:00:16Z])
    end
  end

  test "failed, ambiguous or incomplete renders supply neither leg" do
    [a, b] = @rows

    for reply <- [
          {:error, :timeout},
          {:error, :disconnected},
          {:ok, nil},
          {:ok, "bad JSON"},
          {:ok, [b, a]},
          {:ok, [a]},
          {:ok, [a, a]},
          {:ok, [a, List.replace_at(b, 1, "unavailable")]},
          {:ok, [a, List.replace_at(b, 2, nil)]},
          {:ok, [a, List.replace_at(b, 2, "bad")]},
          {:ok, [a, ["sensor.out", "0", @old, @report]]}
        ] do
      assert BatteryReports.read(@entities, fn _ -> reply end) == %{}
    end
  end

  test "invalid and duplicate IDs never reach the renderer" do
    for id <- [nil, "sensor.in", "sensor.x }}", "script.stop"] do
      entities = put_in(@entities, ["power_discharge", "entity_id"], id)
      assert BatteryReports.read(entities, fn _ -> flunk("rendered") end) == %{}
    end
  end
end
