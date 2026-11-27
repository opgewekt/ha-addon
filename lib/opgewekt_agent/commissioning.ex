defmodule OpgewektAgent.Commissioning do
  @moduledoc """
  Commissioning tests the box can run without controlling anything:
  `grid_meter_reading` and `pv_reading` only watch the device's power
  readings for 30 seconds and check that they arrive and are plausible.
  They run whatever the `control` option, because they write nothing.

  Tests that write (battery, export limit, charger, heat pump, switches)
  stay refused with reason `control_off` until the control loop exists.

  Pure apart from `sample/1`, which reads the current states.
  """

  alias OpgewektAgent.HA.Reading

  @read_only ~w(grid_meter_reading pv_reading)
  @samples 6
  @interval_ms 5_000

  @doc "Whether a test type only reads."
  def read_only?(test_type), do: test_type in @read_only

  @doc "How many samples a reading test takes, and how far apart (ms)."
  def plan, do: {@samples, @interval_ms}

  @doc """
  The power readings of a `commissioning_run`'s asset right now: the
  converted values of its `power` role entities (`power`, `power_l1`, ...),
  `:missing` for unusable states.
  """
  @spec sample(map(), (String.t() -> map() | nil)) :: %{String.t() => {:ok, float()} | :missing}
  def sample(run, state_fun \\ &OpgewektAgent.HA.state/1) do
    for {role, %{"entity_id" => entity_id} = mapping} <- power_entities(run), into: %{} do
      state = state_fun.(entity_id)
      {role, Reading.value(state && state["state"], mapping)}
    end
  end

  defp power_entities(run) do
    run
    |> get_in(["asset", "entities"])
    |> Kernel.||(%{})
    |> Enum.filter(fn {role, mapping} ->
      String.starts_with?(role, "power") and mapping["direction"] == "read"
    end)
  end

  @doc """
  The `commissioning_result` for a reading test from its samples (a list of
  `sample/1` results): passed when every sample has a value for the main
  power role and all values are plausible for the device.
  """
  @spec evaluate(map(), [map()]) :: map()
  def evaluate(%{"test_id" => test_id} = run, samples) do
    {status, result} = check(run, samples)
    %{"test_id" => test_id, "status" => status, "result" => result}
  end

  defp check(run, samples) do
    role =
      if Map.has_key?(get_in(run, ["asset", "entities"]) || %{}, "power"), do: "power", else: nil

    values =
      for sample <- samples,
          {:ok, value} <- [Map.get(sample, role || "power", :missing)],
          do: value

    cond do
      is_nil(role) ->
        {"failed", %{"reason" => "no_power_entity"}}

      length(values) < length(samples) or values == [] ->
        {"failed",
         %{
           "reason" => "missing_readings",
           "samples" => length(samples),
           "values" => length(values)
         }}

      not Enum.all?(values, &plausible?(run, &1)) ->
        {"failed",
         %{"reason" => "implausible", "min_w" => Enum.min(values), "max_w" => Enum.max(values)}}

      true ->
        {"passed",
         %{"samples" => length(values), "min_w" => Enum.min(values), "max_w" => Enum.max(values)}}
    end
  end

  # A house connection stays well under 100 kW either way; solar panels
  # produce between 0 (a little negative at night) and their peak, with
  # some margin
  defp plausible?(%{"test_type" => "pv_reading"} = run, value) do
    peak = get_in(run, ["asset", "specs", "peak_power_w"])
    max = if is_number(peak) and peak > 0, do: peak * 1.3, else: 100_000
    value >= -100 and value <= max
  end

  defp plausible?(_run, value), do: abs(value) <= 100_000
end
