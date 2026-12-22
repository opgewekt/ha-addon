defmodule OpgewektAgent.Control.SunnyBoy.Readings do
  @moduledoc """
  A timestamped snapshot for P1 regulation. HA emits changes, not a
  heartbeat: the inactive half of a directional pair can stay zero for
  hours. Require recent evidence for grid flow and any active battery leg.
  """
  alias OpgewektAgent.HA.Reading
  alias OpgewektAgent.Telemetry.Sources

  @max_age_ms 15_000

  def read(grid, entities, state_fun, now) do
    {grid_w, grid_at} = grid_sample(grid, state_fun, now)
    {battery_w, battery_at} = battery_sample(entities, state_fun, now)
    soc = entities["soc"]

    %{
      grid_w: grid_w,
      grid_at: grid_at,
      battery_w: battery_w,
      battery_at: battery_at,
      soc: value(state_fun.(soc["entity_id"]), soc)
    }
  end

  defp grid_sample(nil, _, _), do: {nil, nil}

  defp grid_sample(source, state_fun, now) do
    ids = source.mapping["entity_ids"] || [source.entity_id]
    states = Map.new(ids, &{&1, state_fun.(&1)})
    samples = for id <- ids, do: {value(states[id], %{}), timestamp(states[id])}

    with {:ok, watts} <- Sources.value(source, &Map.get(states, &1)),
         true <- valid_grid?(samples),
         %DateTime{} = at <- active_time(samples),
         true <- fresh?(at, now) do
      {watts, at}
    else
      _ -> {nil, nil}
    end
  end

  defp valid_grid?([{w, _}]), do: is_number(w)
  defp valid_grid?([{a, _}, {b, _}]), do: directional?(a, b)
  defp valid_grid?(_), do: false

  defp battery_sample(entities, state_fun, now) do
    samples =
      for role <- ~w(power_charge power_discharge) do
        mapping = entities[role]
        state = state_fun.(mapping["entity_id"])
        {value(state, mapping), timestamp(state)}
      end

    [{charge, _}, {discharge, _}] = samples
    at = active_time(samples)

    if directional?(charge, discharge) and (charge == discharge or fresh?(at, now)),
      do: {charge - discharge, at},
      else: {nil, nil}
  end

  defp directional?(a, b),
    do: is_number(a) and is_number(b) and a >= 0 and b >= 0 and (a == 0 or b == 0)

  # A recently reset zero leg must not make a frozen nonzero leg look fresh.
  defp active_time(samples) do
    case Enum.find(samples, fn {w, _} -> w != 0 end) do
      {_, at} ->
        at

      nil ->
        for({_, %DateTime{} = at} <- samples, do: at)
        |> Enum.max(DateTime, fn -> nil end)
    end
  end

  defp value(state, mapping) do
    case Reading.value(state && state["state"], mapping) do
      {:ok, number} -> number
      :missing -> nil
    end
  end

  defp timestamp(%{"last_updated" => time}) when is_binary(time) do
    case DateTime.from_iso8601(time) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp timestamp(_), do: nil

  defp fresh?(nil, _), do: false
  defp fresh?(at, now), do: DateTime.diff(now, at, :millisecond) in -1000..@max_age_ms
end
