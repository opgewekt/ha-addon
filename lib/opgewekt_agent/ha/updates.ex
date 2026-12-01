defmodule OpgewektAgent.HA.Updates do
  @moduledoc """
  What Home Assistant can update, as the box reports it to the platform:
  every `update.*` entity (Home Assistant Core, the operating system, the
  Supervisor, add-ons, HACS repositories and device firmware) with the
  version that runs and the newest one. The platform keeps a version
  history from it (`updates` in the box protocol).

  Values are cleaned so one odd entity can't make the platform refuse the
  whole report: unknown states become `unknown`, texts are cut to the
  platform's limits and release notes links that aren't http(s) are left
  out. Progress percentages are left out too, so an install in progress
  doesn't change the hash every second.

  The hash is SHA-256 of the canonical JSON (entities sorted by id).
  """

  @states ~w(on off unavailable unknown)

  @doc """
  Builds the report from Home Assistant states (`get_states` format) and,
  when available, the entity registry (for the integration).
  """
  @spec build([map()], map()) :: %{hash: String.t(), updates: [map()]}
  def build(states, entity_registry \\ %{}) do
    updates =
      states
      |> Enum.filter(&String.starts_with?(&1["entity_id"] || "", "update."))
      |> Enum.map(&update(&1, entity_registry))
      |> Enum.sort_by(& &1["entity_id"])

    %{hash: hash(updates), updates: updates}
  end

  defp update(%{"entity_id" => entity_id} = state, entity_registry) do
    attributes = Map.get(state, "attributes", %{})

    %{
      "entity_id" => entity_id,
      "integration" => get_in(entity_registry, [entity_id, "platform"]),
      "title" => text(attributes["title"] || attributes["friendly_name"], 255),
      "state" => if(state["state"] in @states, do: state["state"], else: "unknown"),
      "installed_version" => text(attributes["installed_version"], 100),
      "latest_version" => text(attributes["latest_version"], 100),
      "skipped_version" => text(attributes["skipped_version"], 100),
      # A boolean; older Home Assistant versions gave a percentage
      "in_progress" => attributes["in_progress"] not in [nil, false],
      "auto_update" => attributes["auto_update"] == true,
      "release_url" => url(attributes["release_url"]),
      "supported_features" => features(attributes["supported_features"])
    }
  end

  defp text(value, max) when is_binary(value), do: String.slice(value, 0, max)
  defp text(value, max) when is_number(value), do: text(to_string(value), max)
  defp text(_value, _max), do: nil

  defp url("http://" <> _ = url) when byte_size(url) <= 2_048, do: url
  defp url("https://" <> _ = url) when byte_size(url) <= 2_048, do: url
  defp url(_value), do: nil

  defp features(value) when is_integer(value) and value >= 0, do: value
  defp features(_value), do: 0

  defp hash(updates) do
    :crypto.hash(:sha256, JSON.encode!(updates)) |> Base.encode16(case: :lower)
  end
end
