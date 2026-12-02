defmodule OpgewektAgent.HA.Inventory do
  @moduledoc """
  The Home Assistant entities the box reports to the platform, so admins can
  map them to devices.

  Only what energy management can use, to keep a home's privacy: sensors
  with an electrical or battery device class or unit, charging status
  sensors (enum sensors that can be `charging`, such as a car's or a
  charger's status), plug binary sensors (whether a car is plugged into a
  charger), the controllable
  domains `number`, `select`, `switch`, `button` and `input_button`, and
  Opgewekt's own scripts (`script.opgewekt_*`, the battery modes of a control
  configuration; other scripts stay home). Lights, cameras, people, phones'
  locations and the like stay home.

  The hash is SHA-256 of the canonical JSON (entities sorted by id), so the
  same inventory always gives the same hash.
  """

  @sensor_classes ~w(power energy battery current voltage frequency power_factor apparent_power reactive_power)
  @sensor_units ~w(W kW MW Wh kWh MWh % A mA V VA var Hz)
  @control_domains ~w(number select switch button input_button)

  @doc """
  Builds the inventory from Home Assistant states (`get_states` format) and,
  when available, the entity and device registries (for the integration and
  the device name).
  """
  @spec build([map()], map(), map()) :: %{hash: String.t(), entities: [map()]}
  def build(states, entity_registry \\ %{}, device_registry \\ %{}) do
    entities =
      states
      |> Enum.filter(&relevant?/1)
      |> Enum.map(&entity(&1, entity_registry, device_registry))
      |> Enum.sort_by(& &1["entity_id"])

    %{hash: hash(entities), entities: entities}
  end

  @doc "Whether an entity belongs in the inventory."
  def relevant?(%{"entity_id" => entity_id} = state) do
    attributes = Map.get(state, "attributes", %{})

    case domain(entity_id) do
      domain when domain in @control_domains ->
        true

      "script" ->
        String.starts_with?(entity_id, "script.opgewekt_")

      "sensor" ->
        attributes["device_class"] in @sensor_classes or
          attributes["unit_of_measurement"] in @sensor_units or
          charging_status?(attributes)

      "binary_sensor" ->
        attributes["device_class"] == "plug"

      _ ->
        false
    end
  end

  # An enum sensor that tells whether something charges: a car's or a
  # charger's status
  defp charging_status?(%{"device_class" => "enum", "options" => options}) when is_list(options),
    do: Enum.any?(options, &(is_binary(&1) and String.contains?(String.downcase(&1), "charging")))

  defp charging_status?(_attributes), do: false

  defp entity(%{"entity_id" => entity_id} = state, entity_registry, device_registry) do
    attributes = Map.get(state, "attributes", %{})
    registry = Map.get(entity_registry, entity_id, %{})
    device = Map.get(device_registry, registry["device_id"], %{})

    %{
      "entity_id" => entity_id,
      "domain" => domain(entity_id),
      "device_class" => attributes["device_class"],
      "unit" => attributes["unit_of_measurement"],
      "integration" => registry["platform"],
      "device_name" => device["name_by_user"] || device["name"] || attributes["friendly_name"]
    }
  end

  defp domain(entity_id), do: entity_id |> String.split(".", parts: 2) |> hd()

  defp hash(entities) do
    :crypto.hash(:sha256, JSON.encode!(entities)) |> Base.encode16(case: :lower)
  end
end
