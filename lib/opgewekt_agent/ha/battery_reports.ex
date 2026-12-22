defmodule OpgewektAgent.HA.BatteryReports do
  @moduledoc """
  One live HA snapshot of the two SBSE power entities. A report time is
  evidence of an HA entity write, not of an inverter measurement. Keep
  last_updated separate for the existing active-power freshness guard.
  """

  # Pass entity IDs as variables, never as executable template text.
  @template """
  {% set a = states[charge] %}
  {% set b = states[discharge] %}
  {{ [[a.entity_id, a.state, a.last_reported.isoformat(), a.last_updated.isoformat()],
      [b.entity_id, b.state, b.last_reported.isoformat(), b.last_updated.isoformat()]] | to_json }}
  """

  def read(entities, render) do
    a = get_in(entities, ["power_charge", "entity_id"])
    b = get_in(entities, ["power_discharge", "entity_id"])

    with true <- a != b and sensor?(a) and sensor?(b),
         {:ok, result} <- render.(command(a, b)),
         {:ok, [[^a, wa, ra, ua], [^b, wb, rb, ub]]} <- decode(result),
         true <- valid?(wa, ra, ua) and valid?(wb, rb, ub) do
      %{
        a => %{"state" => wa, "last_reported" => ra, "last_updated" => ua},
        b => %{"state" => wb, "last_reported" => rb, "last_updated" => ub}
      }
    else
      _ -> %{}
    end
  end

  defp sensor?(id), do: is_binary(id) and Regex.match?(~r/\Asensor\.[a-z0-9_]+\z/, id)

  defp command(a, b) do
    %{
      "type" => "render_template",
      "template" => @template,
      "variables" => %{"charge" => a, "discharge" => b},
      "strict" => true,
      "report_errors" => true
    }
  end

  defp decode(result) when is_binary(result), do: JSON.decode(result)
  defp decode(result), do: {:ok, result}

  defp valid?(power, report, update)
       when is_binary(power) and is_binary(report) and is_binary(update) do
    with {w, ""} when w >= 0 <- Float.parse(power),
         {:ok, at, _} <- DateTime.from_iso8601(report),
         {:ok, changed, _} <- DateTime.from_iso8601(update) do
      not DateTime.after?(changed, at)
    else
      _ -> false
    end
  end

  defp valid?(_, _, _), do: false
end
