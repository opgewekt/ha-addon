defmodule OpgewektAgent.SolarForecastTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.SolarForecast

  defp start(fetch) do
    start_supervised!(
      {SolarForecast, fetch: fetch, notify: self(), interval_ms: 60_000, name: nil}
    )
  end

  defp result(wh), do: %{"e1" => %{"wh_hours" => %{"2026-12-03T10:00:00+01:00" => wh}}}

  test "keeps the latest report and tells the link when it changed" do
    agent = start_supervised!({Agent, fn -> 400 end})
    entries = [%{"entry_id" => "e1", "domain" => "forecast_solar"}]
    server = start(fn -> {:ok, result(Agent.get(agent, & &1)), entries, "2026.11.3"} end)

    assert_receive {:solar_forecast, :changed}
    assert %{forecasts: [%{"domain" => "forecast_solar"}]} = report = SolarForecast.latest(server)

    # Unchanged: no news
    send(server, :poll)
    _ = :sys.get_state(server)
    refute_received {:solar_forecast, :changed}

    Agent.update(agent, fn _ -> 500 end)
    send(server, :poll)
    assert_receive {:solar_forecast, :changed}
    refute SolarForecast.latest(server).hash == report.hash
  end

  test "has nothing while Home Assistant doesn't answer" do
    server = start(fn -> {:error, :unavailable} end)
    _ = :sys.get_state(server)

    assert SolarForecast.latest(server) == nil
    refute_received {:solar_forecast, :changed}
  end
end
