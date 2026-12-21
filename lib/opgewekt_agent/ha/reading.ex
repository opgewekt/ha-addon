defmodule OpgewektAgent.HA.Reading do
  @moduledoc """
  Turns a Home Assistant state into a value in the platform's units, using
  an entity mapping from the config (`scale`, `invert`): power in W, energy
  in Wh, state of charge in %.

  A state that is `unavailable`, `unknown`, empty or not a number is
  missing data, never 0: a meter that drops out must not look like a house
  that uses nothing.
  """

  @missing ["unavailable", "unknown", "", "none", "None"]

  @doc "Local charger connection from a plug binary sensor or charger status sensor."
  def plugged_in?(state) when is_binary(state) do
    case String.downcase(String.trim(state)) do
      value when value in @missing -> :missing
      value when value in ~w(off false disconnected not_connected unplugged) -> false
      _ -> true
    end
  end

  def plugged_in?(_state), do: :missing

  @doc """
  The converted value of `state` (Home Assistant's state string) for a
  mapping (`%{"scale" => ..., "invert" => ...}`), or `:missing`.

      iex> OpgewektAgent.HA.Reading.value("2.5", %{"scale" => 1000.0, "invert" => false})
      {:ok, 2500.0}

      iex> OpgewektAgent.HA.Reading.value("unavailable", %{"scale" => 1.0})
      :missing
  """
  @spec value(String.t() | nil, map()) :: {:ok, float()} | :missing
  def value(state, mapping \\ %{})

  def value(state, _mapping) when state in @missing or is_nil(state), do: :missing

  def value(state, mapping) when is_binary(state) do
    case Float.parse(String.trim(state)) do
      {number, ""} -> {:ok, convert(number, mapping)}
      _ -> :missing
    end
  end

  def value(state, mapping) when is_number(state), do: {:ok, convert(state * 1.0, mapping)}

  @doc "Read both operands before converting; a partial reading is never a measurement."
  def combined(%{"entity_ids" => [a, b], "operation" => op} = mapping, state_fun)
      when op in ["add", "subtract"] and a != b do
    with {:ok, left} <- raw(state_fun.(a), mapping["unit"]),
         {:ok, right} <- raw(state_fun.(b), mapping["unit"]) do
      result = if op == "add", do: left + right, else: left - right
      {:ok, convert(result, mapping)}
    end
  end

  def combined(_, _), do: :missing

  # HA may change display units after the inventory was used to set the scale.
  defp raw(%{"state" => state, "attributes" => %{"unit_of_measurement" => unit}}, unit)
       when is_binary(unit) and (is_binary(state) or is_number(state)), do: value(state)

  defp raw(_, _), do: :missing

  defp convert(number, mapping) do
    scaled = number * scale(mapping)
    if mapping["invert"] == true, do: -scaled, else: scaled
  end

  defp scale(%{"scale" => scale}) when is_number(scale) and scale != 0, do: scale * 1.0
  defp scale(_mapping), do: 1.0

  @doc """
  The value to write for a platform value: the inverse of `value/2`, so a
  set-point in W reaches an entity that expects kW correctly.
  """
  @spec to_entity(number(), map()) :: float()
  def to_entity(value, mapping) do
    value = value * 1.0
    value = if mapping["invert"] == true, do: -value, else: value
    value / scale(mapping)
  end
end
