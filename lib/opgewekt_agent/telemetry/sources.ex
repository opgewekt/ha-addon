defmodule OpgewektAgent.Telemetry.Sources do
  @moduledoc """
  What telemetry samples: the read roles of the active devices in the
  applied config, at the decided rates (phase 2, decision 4): power every
  10 s, state of charge and energy counters every 60 s.

  Samples are taken on wall-clock slots (every 10 s, the minute slots are
  the ones at :00), so they line up across devices. Each sample is the
  entity's latest state in Home Assistant, converted with the mapping
  (`OpgewektAgent.HA.Reading`); a missing state gives no sample, never 0.

  Pure; `read/3` takes a function for the states.
  """

  alias OpgewektAgent.HA.Reading

  @every_10_s ~w(power power_l1 power_l2 power_l3)
  @every_60_s ~w(soc energy_total energy_import_total energy_export_total energy_charge_total energy_discharge_total)

  @type source :: %{
          asset_id: String.t(),
          asset: String.t(),
          kind: String.t() | nil,
          metric: String.t(),
          entity_id: String.t(),
          mapping: map(),
          every_s: 10 | 60
        }

  @doc "The sources of a stored config (`%{\"version\", \"payload\"}`), or [] without one."
  @spec from_config(map() | nil) :: [source()]
  def from_config(%{"payload" => %{"assets" => assets}}) when is_list(assets) do
    for %{"id" => asset_id} = asset <- assets,
        {role, %{"direction" => "read", "entity_id" => entity_id} = mapping} <-
          Enum.sort(asset["entities"] || %{}),
        every_s = rate(role) do
      %{
        asset_id: asset_id,
        asset: asset["name"] || asset["kind"] || asset_id,
        kind: asset["kind"],
        metric: role,
        entity_id: entity_id,
        mapping: mapping,
        every_s: every_s
      }
    end
  end

  def from_config(_config), do: []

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
        state = state_fun.(source.entity_id),
        {:ok, value} <- [Reading.value(state && state["state"], source.mapping)] do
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
      state = state_fun.(source.entity_id)

      case Reading.value(state && state["state"], source.mapping) do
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
