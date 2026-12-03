defmodule OpgewektAgent.HA.SolarForecast do
  @moduledoc """
  Home Assistant's solar forecast, as the box reports it to the platform
  (`solar_forecast` in the box protocol): the result of the websocket
  command `energy/solar_forecast`, one entry per forecast integration
  linked to a solar source in the Energy settings, with the integration's
  domain from `config_entries/get`.

  Each entry's `wh_hours` is the energy per period in Wh, keyed by the
  period's start. Home Assistant before 2026.11 keyed Forecast.Solar's
  periods by their end; those are moved to their start here, the way Home
  Assistant does it now (each value to the previous key; a zero at
  midnight only starts a new day).

  Values that aren't numbers or are negative are left out. The hash is
  SHA-256 of the entries with their periods sorted, so the box sends the
  forecast only when it changed.
  """

  @max_entries 10
  @max_points 2_000

  @doc """
  Builds the report from `energy/solar_forecast`'s result (config entry id
  => `%{"wh_hours" => %{timestamp => wh}}`), the config entries (for the
  domains) and the Home Assistant version.
  """
  @spec build(map(), [map()], String.t() | nil) :: %{hash: String.t(), forecasts: [map()]}
  def build(result, config_entries, ha_version) when is_map(result) do
    domains = Map.new(config_entries, &{&1["entry_id"], &1["domain"]})

    forecasts =
      result
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(@max_entries)
      |> Enum.map(fn {entry_id, forecast} ->
        domain = domains[entry_id]
        points = forecast |> wh_hours() |> by_period_start(domain, ha_version)
        %{"entry_id" => entry_id, "domain" => domain, "points" => points}
      end)

    hash =
      :crypto.hash(
        :sha256,
        JSON.encode!(Enum.map(forecasts, &[&1["entry_id"], &1["domain"], &1["points"]]))
      )
      |> Base.encode16(case: :lower)

    %{
      hash: hash,
      forecasts:
        Enum.map(forecasts, fn forecast ->
          forecast
          |> Map.delete("points")
          |> Map.put("wh_hours", Map.new(forecast["points"], fn [ts, wh] -> {ts, wh} end))
        end)
    }
  end

  def build(_result, config_entries, ha_version), do: build(%{}, config_entries, ha_version)

  # Sorted [timestamp, wh] pairs, numbers from 0 only
  defp wh_hours(%{"wh_hours" => wh_hours}) when is_map(wh_hours) do
    wh_hours
    |> Enum.filter(fn {ts, wh} -> is_binary(ts) and is_number(wh) and wh >= 0 end)
    |> Enum.flat_map(fn {ts, wh} ->
      case DateTime.from_iso8601(ts) do
        {:ok, datetime, _offset} -> [{datetime, ts, wh}]
        {:error, _} -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0), DateTime)
    |> Enum.take(@max_points)
    |> Enum.map(fn {_datetime, ts, wh} -> [ts, wh] end)
  end

  defp wh_hours(_forecast), do: []

  @doc false
  # Forecast.Solar before Home Assistant 2026.11: from period ends to starts
  def by_period_start(points, "forecast_solar", ha_version) do
    if keyed_by_end?(ha_version) do
      points
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.reject(fn [_start, [end_ts, wh]] -> wh == 0 and midnight?(end_ts) end)
      |> Enum.map(fn [[start_ts, _], [_end_ts, wh]] -> [start_ts, wh] end)
    else
      points
    end
  end

  def by_period_start(points, _domain, _ha_version), do: points

  defp keyed_by_end?(version) when is_binary(version) do
    case version |> String.split(".") |> Enum.take(2) |> Enum.map(&Integer.parse/1) do
      [{year, _}, {month, _}] -> {year, month} < {2026, 11}
      _ -> false
    end
  end

  defp keyed_by_end?(_version), do: false

  # Local midnight: the timestamps carry Home Assistant's time zone
  defp midnight?(ts), do: String.contains?(ts, "T00:00:00")
end
