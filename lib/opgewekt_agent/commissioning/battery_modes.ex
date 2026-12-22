defmodule OpgewektAgent.Commissioning.BatteryModes do
  @moduledoc """
  The `battery_modes` commissioning test (brief sections 5 and 13.5),
  modelled on evcc's `verifybatterymodes`: from `normal` to each mapped
  mode and back, watching the battery's power, and always ending in
  `normal`.

  Per step the mode's script runs, again every 30 s while the step lasts
  (the keep-alive the control loop will use too). The battery's power is
  read every 2 s. Judge readings from 20 s onward, or from 40 s on Sunny
  Boy to allow for standby wake-up. Power is positive while charging (the
  platform's convention); within ±100 W the battery counts as idle:

  | Mode | Passes when every judged reading is |
  |------|-------------------------------------|
  | `hold_discharge` | ≥ −100 W (not discharging) |
  | `charge` | > 100 W (charging) |
  | `hold_charge` | ≤ 100 W (not charging) |
  | `discharge` | < −100 W (discharging) |
  | `normal` | anything (only readings must arrive) |

  `charge` is skipped (not failed) when the battery is full (98 % or more),
  `discharge` when it is at 10 % or less: the battery can't show it then.
  The test passes when no step failed and at least one mode other than
  `normal` passed.

  The Sunny Boy adapter requires all five scripts, valid SOC and room for
  both directions. It fails instead of passing with a skipped direction.
  Its `:activate_with` callback passes a signed pulse of at most 500 W.

  The result is a flat map (the platform stores no nesting):
  `"<mode>" => "ok" | "failed" | "skipped"` and `"<mode>_min_w"`,
  `"<mode>_max_w"` per step, plus `"reason"` when it failed.

  Pure apart from the functions in `opts`, so tests run it with a fake
  battery and no waiting:

    * `:activate` - `fn entity_id -> :ok | {:error, reason} end`
    * `:power` - `fn -> {:ok, watts} | :missing end`
    * `:soc` - `fn -> {:ok, pct} | :missing end`
    * `:sleep` - `fn ms -> any end`
    * `:log` - `fn text -> any end` (optional)
    * `:step_ms`, `:settle_ms`, `:sample_ms`, `:keepalive_ms` - timings
  """

  alias OpgewektAgent.Control.SunnyBoy

  @modes ~w(hold_discharge charge hold_charge discharge)
  @idle_w 100

  @doc "The modes a battery has mapped besides `normal`, in test order."
  @spec mapped_modes(map()) :: [String.t()]
  def mapped_modes(entities), do: Enum.filter(@modes, &Map.has_key?(entities, "mode_" <> &1))

  @doc """
  Checks that the asset can be tested: `{:ok, normal_entity, [{mode,
  entity}]}`, or `{:error, reason}`.
  """
  @spec prepare(map()) :: {:ok, String.t(), [{String.t(), String.t()}]} | {:error, String.t()}
  def prepare(run) do
    entities = get_in(run, ["asset", "entities"]) || %{}

    if SunnyBoy.enabled?(run["asset"]) and not SunnyBoy.configured?(run["asset"]) do
      {:error, "invalid_sbse_mapping"}
    else
      prepare_entities(entities)
    end
  end

  defp prepare_entities(entities) do
    case {entities["mode_normal"], mapped_modes(entities)} do
      {nil, _} ->
        {:error, "no_normal_mode"}

      {_, []} ->
        {:error, "no_modes"}

      {%{"entity_id" => normal}, modes} ->
        {:ok, normal, for(m <- modes, do: {m, entities["mode_" <> m]["entity_id"]})}
    end
  end

  @doc "Runs the test; returns the `result` map and the status."
  @spec run(map(), keyword()) :: {String.t(), map()}
  def run(run, opts) do
    opts = Keyword.merge(defaults(run["asset"]), opts)

    case prepare(run) do
      {:ok, normal, modes} ->
        try do
          steps(normal, modes, test_options(run["asset"], opts))
        after
          # Whatever happened, give the battery back to the inverter
          opts[:activate].(normal)
        end

      {:error, reason} ->
        {"failed", %{"reason" => reason}}
    end
  end

  # No script defaults to moving energy. Only a supervised commissioning
  # run asks for a small test pulse, checking SOC before every activation.
  defp test_options(asset, opts) do
    if SunnyBoy.enabled?(asset) do
      specs = asset["specs"]
      floor = max(opts[:min_soc] || 0, SunnyBoy.floor_pct(specs))

      pulse = fn
        "script.opgewekt_sbse_charge" -> -trunc(min(500, specs["max_charge_w"]))
        "script.opgewekt_sbse_discharge" -> trunc(min(500, specs["max_discharge_w"]))
        _ -> 0
      end

      activate = fn entity ->
        watts = pulse.(entity)

        case opts[:soc].() do
          {:ok, soc} when is_number(soc) and soc >= 0 and soc <= 100 ->
            if (watts > 0 and soc <= floor) or (watts < 0 and soc >= 98) do
              {:error, :soc_limit}
            else
              opts[:activate_with].(entity, %{"setpoint_w" => watts})
            end

          _ ->
            {:error, :missing_soc}
        end
      end

      Keyword.put(opts, :activate, activate)
    else
      opts
    end
  end

  defp defaults(asset) do
    [
      step_ms: 60_000,
      settle_ms: if(SunnyBoy.enabled?(asset), do: 40_000, else: 20_000),
      sample_ms: 2_000,
      keepalive_ms: 30_000,
      log: fn _ -> :ok end
    ]
  end

  defp steps(normal, modes, opts) do
    with {:ok, baseline} <- step("normal", normal, opts) do
      result = record(%{}, "normal", baseline)

      Enum.reduce_while(modes, result, fn {mode, entity}, result ->
        with {:ok, outcome} <- step(mode, entity, opts),
             result = record(result, mode, outcome),
             {:ok, back} <- step("normal", normal, opts) do
          {:cont, record(result, "normal", back)}
        else
          {:error, reason} -> {:halt, Map.put(result, "reason", reason)}
        end
      end)
      |> verdict()
    else
      {:error, reason} -> {"failed", %{"reason" => reason}}
    end
  end

  # One step: switch, wait, judge. {:ok, {status, readings}} or {:error, reason}
  defp step(mode, entity, opts) do
    opts[:log].("Battery mode #{mode}")

    with :ok <- activate(entity, opts) do
      soc = opts[:soc].()

      if skip?(mode, soc) do
        {:ok, {"skipped", []}}
      else
        samples = watch(mode, entity, opts)
        judged = for {at, {:ok, w}} <- samples, at >= opts[:settle_ms], do: w

        cond do
          List.keymember?(samples, :error, 0) -> {:error, "keepalive_failed"}
          length(judged) < 3 -> {:error, "missing_readings"}
          Enum.all?(judged, &expected?(mode, &1)) -> {:ok, {"ok", judged}}
          true -> {:ok, {"failed", judged}}
        end
      end
    end
  end

  defp activate(entity, opts) do
    case opts[:activate].(entity) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "activate_failed: #{entity} #{inspect(reason)}" |> String.slice(0, 200)}
    end
  end

  # Readings over the step, as {ms into the step, reading}; the mode is
  # run again every keepalive_ms (not normal: it needs no keep-alive)
  defp watch(mode, entity, opts) do
    0..(opts[:step_ms] - opts[:sample_ms])//opts[:sample_ms]
    |> Enum.reduce_while([], fn at, samples ->
      refresh? = at > 0 and mode != "normal" and rem(at, opts[:keepalive_ms]) == 0

      if refresh? and activate(entity, opts) != :ok do
        {:halt, [{:error, :keepalive_failed}]}
      else
        opts[:sleep].(opts[:sample_ms])
        {:cont, [{at + opts[:sample_ms], opts[:power].()} | samples]}
      end
    end)
  end

  defp skip?("charge", {:ok, soc}), do: soc >= 98
  defp skip?("discharge", {:ok, soc}), do: soc <= 10
  defp skip?(_mode, _soc), do: false

  defp expected?("normal", _w), do: true
  defp expected?("hold_discharge", w), do: w >= -@idle_w
  defp expected?("charge", w), do: w > @idle_w
  defp expected?("hold_charge", w), do: w <= @idle_w
  defp expected?("discharge", w), do: w < -@idle_w

  # The step's outcome in the flat result. Normal steps only add their
  # range (any power is fine), widened over all normal steps
  defp record(result, "normal", {_status, readings}) do
    result
    |> widen("normal_min_w", readings, &min/2)
    |> widen("normal_max_w", readings, &max/2)
  end

  defp record(result, mode, {status, readings}) do
    result
    |> Map.put(mode, status)
    |> then(&if(readings == [], do: &1, else: Map.merge(&1, range(mode, readings))))
  end

  defp range(mode, readings),
    do: %{"#{mode}_min_w" => Enum.min(readings), "#{mode}_max_w" => Enum.max(readings)}

  defp widen(result, _key, [], _fun), do: result

  defp widen(result, key, readings, fun) do
    value = Enum.reduce(readings, fun)
    Map.update(result, key, value, &fun.(&1, value))
  end

  defp verdict(%{"reason" => _} = result), do: {"failed", result}

  defp verdict(result) do
    statuses = for mode <- @modes, status = result[mode], do: status

    cond do
      "failed" in statuses ->
        failed = Enum.filter(@modes, &(result[&1] == "failed"))
        {"failed", Map.put(result, "reason", "mode_not_followed: " <> Enum.join(failed, ", "))}

      "ok" in statuses ->
        {"passed", result}

      true ->
        {"failed", Map.put(result, "reason", "no_mode_could_be_checked")}
    end
  end
end
