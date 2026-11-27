defmodule OpgewektAgent.Commissioning do
  @moduledoc """
  Commissioning tests the box can run without controlling anything:
  `grid_meter_reading`, `pv_reading` and `battery_reading` only watch the
  device's readings for 30 seconds and check that they arrive and are
  plausible. They run whatever the `control` option, because they write
  nothing.

  Tests that write (battery set-points, export limit, charger, heat pump,
  switches) stay refused with reason `control_off` until the control loop
  exists.

  Readings go through `OpgewektAgent.Telemetry.Sources`, so a battery's
  separate charge and discharge sensors are combined into `power` as in
  telemetry. Pure apart from `sample/2`, which reads the current states.
  """

  alias OpgewektAgent.Telemetry.Sources

  @read_only ~w(grid_meter_reading pv_reading battery_reading)
  @samples 6
  @interval_ms 5_000

  @doc "Whether a test type only reads."
  def read_only?(test_type), do: test_type in @read_only

  @doc "How many samples a reading test takes, and how far apart (ms)."
  def plan, do: {@samples, @interval_ms}

  @doc """
  The readings of a `commissioning_run`'s asset right now: power (`power`,
  `power_l1`, ...) and state of charge, converted, `:missing` for unusable
  states.
  """
  @spec sample(map(), (String.t() -> map() | nil)) :: %{String.t() => {:ok, float()} | :missing}
  def sample(run, state_fun \\ &OpgewektAgent.HA.state/1) do
    for source <- sources(run), into: %{}, do: {source.metric, Sources.value(source, state_fun)}
  end

  defp sources(run) do
    asset = Map.put_new(run["asset"] || %{}, "id", run["asset_id"] || "asset")

    %{"payload" => %{"assets" => [asset]}}
    |> Sources.from_config()
    |> Enum.filter(&(&1.metric == "soc" or String.starts_with?(&1.metric, "power")))
  end

  @doc """
  The `commissioning_result` for a reading test from its samples (a list of
  `sample/2` results): passed when every sample has the readings the test
  needs (power; for a battery also its state of charge) and all are
  plausible.
  """
  @spec evaluate(map(), [map()]) :: map()
  def evaluate(%{"test_id" => test_id} = run, samples) do
    {status, result} = check(run, samples)
    %{"test_id" => test_id, "status" => status, "result" => result}
  end

  defp check(run, samples) do
    metrics = run |> sources() |> MapSet.new(& &1.metric)
    power = values(samples, "power")

    cond do
      "power" not in metrics ->
        {"failed", %{"reason" => "no_power_entity"}}

      run["test_type"] == "battery_reading" and "soc" not in metrics ->
        {"failed", %{"reason" => "no_soc_entity"}}

      missing?(samples, power) or
          (run["test_type"] == "battery_reading" and missing?(samples, values(samples, "soc"))) ->
        {"failed",
         %{
           "reason" => "missing_readings",
           "samples" => length(samples),
           "values" => length(power)
         }}

      not Enum.all?(power, &plausible?(run, &1)) ->
        {"failed",
         %{"reason" => "implausible", "min_w" => Enum.min(power), "max_w" => Enum.max(power)}}

      run["test_type"] == "battery_reading" and
          not Enum.all?(values(samples, "soc"), &(&1 >= 0 and &1 <= 100)) ->
        {"failed", %{"reason" => "implausible_soc"}}

      true ->
        {"passed", passed(run, samples, power)}
    end
  end

  defp values(samples, metric),
    do: for(sample <- samples, {:ok, value} <- [Map.get(sample, metric, :missing)], do: value)

  defp missing?(samples, values), do: values == [] or length(values) < length(samples)

  defp passed(run, samples, power) do
    result = %{"samples" => length(power), "min_w" => Enum.min(power), "max_w" => Enum.max(power)}

    if run["test_type"] == "battery_reading",
      do: Map.put(result, "soc_pct", List.last(values(samples, "soc"))),
      else: result
  end

  # A house connection or battery stays well under 100 kW either way; solar
  # panels produce between 0 (a little negative at night) and their peak,
  # with some margin
  defp plausible?(%{"test_type" => "pv_reading"} = run, value) do
    peak = get_in(run, ["asset", "specs", "peak_power_w"])
    max = if is_number(peak) and peak > 0, do: peak * 1.3, else: 100_000
    value >= -100 and value <= max
  end

  defp plausible?(_run, value), do: abs(value) <= 100_000
end
