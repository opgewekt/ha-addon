defmodule OpgewektAgent.Telemetry.Sources do
  @moduledoc """
  What telemetry samples: the read roles of the active devices in the
  applied config, at the decided rates (phase 2, decision 4): power every
  10 s, state of charge, a battery's state of health and energy counters
  every 60 s.

  Samples are taken on wall-clock slots (every 10 s, the minute slots are
  the ones at :00), so they line up across devices. Each sample is the
  entity's latest state in Home Assistant, converted with the mapping
  (`OpgewektAgent.HA.Reading`); a missing state gives no sample, never 0.

  A battery that maps `power_charge` and `power_discharge` (two positive
  sensors) instead of `power` gets one `power` source combining them:
  charge minus discharge, positive when charging.

  Pure; `read/3` takes a function for the states.
  """

  alias OpgewektAgent.HA.Reading

  @every_10_s ~w(power power_l1 power_l2 power_l3)
  @every_60_s ~w(soc state_of_health energy_total energy_import_total energy_export_total energy_charge_total energy_discharge_total)

  @type source :: %{
          asset_id: String.t(),
          asset: String.t(),
          kind: String.t() | nil,
          metric: String.t(),
          entity_id: String.t(),
          mapping: map(),
          connected: map() | nil,
          every_s: 10 | 60,
          parts: [{String.t(), map(), 1 | -1}] | nil
        }

  @doc "The sources of a stored config (`%{\"version\", \"payload\"}`), or [] without one."
  @spec from_config(map() | nil) :: [source()]
  def from_config(%{"payload" => %{"assets" => assets}}) when is_list(assets) do
    Enum.flat_map(assets, fn
      %{"id" => _} = asset -> asset_sources(asset)
      _asset -> []
    end)
  end

  def from_config(_config), do: []

  defp asset_sources(asset) do
    entities =
      for {role, %{"direction" => "read"} = mapping} <- asset["entities"] || %{},
          is_binary(primary_id(mapping)),
          into: %{},
          do: {role, mapping}

    single =
      for {role, mapping} <- Enum.sort(entities), every_s = rate(role) do
        source(asset, role, mapping, every_s, nil)
      end

    parts =
      for {role, sign} <- [{"power_charge", 1}, {"power_discharge", -1}],
          mapping = entities[role],
          do: {primary_id(mapping), mapping, sign}

    if parts != [] and not Map.has_key?(entities, "power") do
      [{_entity_id, mapping, _sign} | _] = parts
      single ++ [source(asset, "power", mapping, 10, parts)]
    else
      single
    end
  end

  # Use the first id for source diagnostics, never as a fallback value.
  defp primary_id(%{"entity_ids" => [id, _]}), do: id
  defp primary_id(mapping), do: mapping["entity_id"]

  defp source(asset, role, mapping, every_s, parts) do
    %{
      asset_id: asset["id"],
      asset: asset["name"] || asset["kind"] || asset["id"],
      kind: asset["kind"],
      metric: role,
      entity_id: primary_id(mapping),
      mapping: mapping,
      connected:
        if(asset["kind"] == "ev_charger" and role in @every_10_s,
          do: get_in(asset, ["entities", "connected"])
        ),
      every_s: every_s,
      parts: parts
    }
  end

  @doc """
  The current value of a source in the platform's units, or `:missing`. A
  combined source is missing when any of its parts is.
  """
  @spec value(source(), (String.t() -> map() | nil)) :: {:ok, float()} | :missing
  # The car's own power sensor follows it to other chargers. Sample zero
  # while unplugged so a partial quarter isn't averaged over charging time alone.
  def value(%{connected: %{"entity_id" => id}} = source, state_fun) do
    case Reading.plugged_in?(state_fun.(id)["state"]) do
      true -> measured_value(source, state_fun)
      false -> {:ok, 0.0}
      :missing -> :missing
    end
  end

  def value(source, state_fun), do: measured_value(source, state_fun)

  defp measured_value(%{parts: [_ | _] = parts}, state_fun) do
    Enum.reduce_while(parts, {:ok, 0.0}, fn {entity_id, mapping, sign}, {:ok, sum} ->
      case entity_value(entity_id, mapping, state_fun) do
        {:ok, value} -> {:cont, {:ok, sum + sign * value}}
        :missing -> {:halt, :missing}
      end
    end)
  end

  defp measured_value(source, state_fun),
    do: entity_value(source.entity_id, source.mapping, state_fun)

  defp entity_value(_id, %{"entity_ids" => _} = mapping, state_fun),
    do: Reading.combined(mapping, state_fun)

  defp entity_value(entity_id, mapping, state_fun) do
    state = state_fun.(entity_id)
    Reading.value(state && state["state"], mapping)
  end

  defp rate(role) when role in @every_10_s, do: 10
  defp rate(role) when role in @every_60_s, do: 60
  defp rate(_role), do: nil

  @doc """
  The current values for a `live` message (box protocol 4.6): the power
  roles and state of charge of the sources, converted, with the device's
  kind. Missing values are left out.
  """
  @spec live([source()], (String.t() -> map() | nil)) :: [map()]
  def live(sources, state_fun) do
    for %{metric: metric, kind: kind} = source <- sources,
        is_binary(kind) and (metric == "soc" or String.starts_with?(metric, "power")),
        {:ok, value} <- [value(source, state_fun)] do
      %{"asset_id" => source.asset_id, "kind" => kind, "metric" => metric, "value" => value}
    end
  end

  @doc "The slot (whole Unix seconds, a multiple of 10) closest to `now`."
  @spec slot(DateTime.t()) :: integer()
  def slot(%DateTime{} = now) do
    ms = DateTime.to_unix(now, :millisecond)
    div(ms + 5_000, 10_000) * 10
  end

  @doc "Whether a slot is a minute slot (:00)."
  def minute?(slot), do: rem(slot, 60) == 0

  @doc "The sources due in a slot."
  @spec due([source()], integer()) :: [source()]
  def due(sources, slot), do: Enum.filter(sources, &(&1.every_s == 10 or minute?(slot)))

  @doc """
  Reads the sources for a slot: the samples (in the platform's format) and,
  per source, whether it had a value.
  """
  @spec read([source()], integer(), (String.t() -> map() | nil)) ::
          {[map()], [{source(), :ok | :missing}]}
  def read(sources, slot, state_fun) do
    ts = slot |> DateTime.from_unix!() |> DateTime.to_iso8601()

    Enum.reduce(Enum.reverse(sources), {[], []}, fn source, {samples, seen} ->
      case value(source, state_fun) do
        {:ok, value} ->
          sample = %{
            "metric" => source.metric,
            "asset_id" => source.asset_id,
            "ts" => ts,
            "value" => value
          }

          {[sample | samples], [{source, :ok} | seen]}

        :missing ->
          {samples, [{source, :missing} | seen]}
      end
    end)
  end
end
