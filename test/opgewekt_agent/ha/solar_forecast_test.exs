defmodule OpgewektAgent.HA.SolarForecastTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA.SolarForecast

  @entries [
    %{"entry_id" => "east", "domain" => "forecast_solar", "title" => "Zon oost"},
    %{"entry_id" => "west", "domain" => "forecast_solar", "title" => "Zon west"}
  ]

  test "reports each linked integration with its domain" do
    result = %{
      "west" => %{"wh_hours" => %{"2026-12-03T13:00:00+01:00" => 300}},
      "east" => %{
        "wh_hours" => %{
          "2026-12-03T10:00:00+01:00" => 410.5,
          "2026-12-03T09:00:00+01:00" => 120,
          "2026-12-03T11:00:00+01:00" => "lots",
          "bad" => 5,
          "2026-12-03T12:00:00+01:00" => -1
        }
      }
    }

    report = SolarForecast.build(result, @entries, "2026.11.3")

    assert [
             %{"entry_id" => "east", "domain" => "forecast_solar", "wh_hours" => east},
             %{"entry_id" => "west", "domain" => "forecast_solar"}
           ] = report.forecasts

    assert east == %{"2026-12-03T09:00:00+01:00" => 120, "2026-12-03T10:00:00+01:00" => 410.5}
    assert byte_size(report.hash) == 64
  end

  test "the hash changes only with the forecast" do
    result = %{"east" => %{"wh_hours" => %{"2026-12-03T10:00:00+01:00" => 400}}}
    changed = %{"east" => %{"wh_hours" => %{"2026-12-03T10:00:00+01:00" => 401}}}

    assert SolarForecast.build(result, @entries, "2026.11.3").hash ==
             SolarForecast.build(result, @entries, "2026.11.3").hash

    refute SolarForecast.build(result, @entries, "2026.11.3").hash ==
             SolarForecast.build(changed, @entries, "2026.11.3").hash
  end

  test "nothing linked, or an unknown integration" do
    assert %{forecasts: []} = SolarForecast.build(%{}, [], "2026.11.3")
    assert %{forecasts: []} = SolarForecast.build(nil, [], "2026.11.3")

    assert %{forecasts: [%{"domain" => nil}]} =
             SolarForecast.build(%{"x" => %{"wh_hours" => %{}}}, [], "2026.11.3")
  end

  # Home Assistant before 2026.11 keyed Forecast.Solar's periods by their end
  test "moves Forecast.Solar's periods to their start on older Home Assistant" do
    points = [
      ["2026-10-02T19:00:00+02:00", 20],
      # A new API day, not a period that ended at midnight
      ["2026-10-03T00:00:00+02:00", 0],
      # Sunrise
      ["2026-10-03T07:40:00+02:00", 0],
      ["2026-10-03T08:00:00+02:00", 30],
      ["2026-10-03T09:00:00+02:00", 400]
    ]

    assert SolarForecast.by_period_start(points, "forecast_solar", "2026.10.4") == [
             ["2026-10-03T00:00:00+02:00", 0],
             ["2026-10-03T07:40:00+02:00", 30],
             ["2026-10-03T08:00:00+02:00", 400]
           ]

    assert SolarForecast.by_period_start(points, "forecast_solar", "2026.11.0") == points
    assert SolarForecast.by_period_start(points, "solcast_solar", "2026.10.4") == points
  end
end
