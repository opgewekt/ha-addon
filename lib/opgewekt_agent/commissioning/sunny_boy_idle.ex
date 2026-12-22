defmodule OpgewektAgent.Commissioning.SunnyBoyIdle do
  @moduledoc """
  Evidence for an SBSE stop. Polling the HA cache twice is not two reports.
  Both directional sensors must report after the acknowledged zero and
  advance independently before we can release control.
  """
  alias OpgewektAgent.HA.Reading

  @roles ~w(power_charge power_discharge)
  @max_age_ms 15_000

  def new(ack), do: %{since: ack, first: nil, confirmed?: false}

  def reporting?(entities, states, now) do
    get_in(entities, ["power_charge", "entity_id"]) !=
      get_in(entities, ["power_discharge", "entity_id"]) and
      match?([_, _], reports(entities, states, now))
  end

  def observe(proof, entities, states, now) do
    case reports(entities, states, now) do
      [{a, charge}, {b, discharge}] when charge == 0 and discharge == 0 ->
        cond do
          not DateTime.after?(a, proof.since) or not DateTime.after?(b, proof.since) ->
            new(proof.since)

          is_nil(proof.first) ->
            %{proof | first: {a, b}}

          true ->
            {x, y} = proof.first
            %{proof | confirmed?: DateTime.after?(a, x) and DateTime.after?(b, y)}
        end

      _ ->
        new(now)
    end
  end

  defp reports(entities, states, now) do
    for role <- @roles,
        mapping = entities[role],
        state = states[mapping["entity_id"]],
        {:ok, w} <- [Reading.value(state["state"], mapping)],
        time = state["last_reported"],
        is_binary(time),
        {:ok, at, _} <- [DateTime.from_iso8601(time)],
        DateTime.diff(now, at, :millisecond) in 0..@max_age_ms,
        do: {at, w}
  end
end
