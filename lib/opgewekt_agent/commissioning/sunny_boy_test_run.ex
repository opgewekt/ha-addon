defmodule OpgewektAgent.Commissioning.SunnyBoyTestRun do
  @moduledoc """
  Supervised SBSE commissioning. A cold battery can take more than a minute
  to draw power. Only the verdict waits for it; safety checks never wait.
  """
  alias OpgewektAgent.Commissioning.SunnyBoyIdle
  alias OpgewektAgent.Control.SunnyBoy
  alias OpgewektAgent.Telemetry.Sources

  @sample_ms 2_000
  @refresh_ms 30_000
  @idle_w 100

  def run(run, normal, modes, opts) do
    with {:ok, grid} <- grid_source(run) do
      ctx = context(run, grid, opts)

      if SunnyBoyIdle.reporting?(ctx.entities, ctx.reports.(), ctx.utc.()) do
        run_steps(ctx, normal, modes)
      else
        {"failed", %{"reason" => "missing_power_reports"}}
      end
    else
      {:error, reason} -> {"failed", %{"reason" => reason}}
    end
  end

  defp run_steps(ctx, normal, modes) do
    result =
      try do
        sequence = [{"normal", normal} | Enum.flat_map(modes, &[&1, {"normal", normal}])]

        Enum.reduce_while(sequence, %{}, fn {mode, entity}, result ->
          ctx.log.("Battery mode " <> mode)
          target = target(mode, ctx.specs)

          started = ctx.clock.()

          with :ok <- start(ctx, mode, entity, target),
               {:ok, samples} <- watch(ctx, mode, entity, target, started) do
            judge(ctx, mode, samples, result)
          else
            {:error, reason} -> {:halt, Map.put(result, "reason", reason)}
          end
        end)
      catch
        kind, reason ->
          ctx.write.(normal, %{"setpoint_w" => 0})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    # A successful sequence already ended with a verified normal step.
    if result["reason"] do
      case restore(ctx, normal) do
        :ok ->
          {"failed", Map.put(result, "idle_verified", true)}

        :error ->
          {"failed",
           Map.merge(result, %{"reason" => "idle_unconfirmed", "cause" => result["reason"]})}
      end
    else
      {"passed", Map.put(result, "idle_verified", true)}
    end
  end

  @doc "Validate before the link pauses control or registers a recovery write."
  def grid_source(run) do
    safety = run["sbse_safety"] || %{}

    meter = %{
      "id" => "grid",
      "kind" => "grid_meter",
      "entities" => %{"power" => safety["grid_power"]}
    }

    with [grid] <- Sources.from_config(%{"payload" => %{"assets" => [meter]}}),
         cap when is_number(cap) and cap > 0 <- safety["max_grid_import_w"],
         floor when is_number(floor) and floor >= 0 and floor < 98 <- safety["min_soc_pct"] do
      {:ok, grid}
    else
      _ -> {:error, "missing_grid_safety"}
    end
  end

  defp context(%{"asset" => asset, "sbse_safety" => safety}, grid, opts) do
    utc = opts[:utc_now] || (&DateTime.utc_now/0)

    fetch = opts[:battery_reports] || (&OpgewektAgent.HA.battery_reports/1)

    reports = fn ->
      if opts[:available?].(), do: fetch.(asset["entities"]), else: %{}
    end

    cap = safety["max_grid_import_w"]
    floor = max(safety["min_soc_pct"], opts[:min_soc] || 0)

    %{
      reports: reports,
      grid: grid,
      utc: utc,
      entities: asset["entities"],
      state_fun: opts[:state_fun],
      available?: opts[:available?],
      cap: min(cap, opts[:cap_w] || cap),
      floor: max(floor, SunnyBoy.floor_pct(asset["specs"])),
      specs: asset["specs"],
      write: opts[:activate_with],
      sleep: opts[:sleep],
      clock: opts[:clock] || fn -> System.monotonic_time(:millisecond) end,
      log: opts[:log] || fn _ -> :ok end
    }
  end

  defp target("charge", specs), do: -trunc(min(500, specs["max_charge_w"]))
  defp target("discharge", specs), do: trunc(min(500, specs["max_discharge_w"]))
  defp target(_, _), do: 0

  defp start(ctx, "normal", entity, _), do: write(ctx, entity, 0)

  defp start(ctx, mode, entity, target) do
    with {:ok, w, _} when w == 0 <- check(ctx, mode, target) do
      write(ctx, entity, target)
    else
      {:ok, _, _} -> {:error, "not_idle"}
      error -> error
    end
  end

  defp write(ctx, entity, target) do
    case ctx.write.(entity, %{"setpoint_w" => target}) do
      :ok -> :ok
      {:error, _} -> {:error, "activate_failed: " <> entity}
    end
  end

  defp check(ctx, mode, target) do
    # One render supplies both the safety verdict and the idle evidence.
    # Only P1 and SOC come from the ordinary cache.
    reports = ctx.reports.()
    now = ctx.utc.()

    readings =
      if ctx.available?.() and SunnyBoyIdle.reporting?(ctx.entities, reports, now) do
        state = fn id -> Map.get_lazy(reports, id, fn -> ctx.state_fun.(id) end) end
        SunnyBoy.Readings.read(ctx.grid, ctx.entities, state, now)
      end

    case readings do
      %{grid_w: grid, battery_w: w, soc: soc}
      when is_number(grid) and is_number(w) and is_number(soc) ->
        cond do
          soc < 0 or soc > 100 or (target < 0 and soc >= 98) or (target > 0 and soc <= ctx.floor) ->
            {:error, "soc_limit"}

          grid >= ctx.cap or (target < 0 and grid - w + abs(target) * 1.05 >= ctx.cap) ->
            {:error, "grid_import_risk"}

          (target < 0 and w < 0) or (target > 0 and w > 0) ->
            {:error, "opposite_direction: " <> mode}

          target > 0 and (grid < 0 or grid - w < target) ->
            {:error, "grid_export_risk"}

          target != 0 and abs(w) > abs(target) + 150 ->
            {:error, "unexpected_power: " <> mode}

          mode in ["hold_charge", "hold_discharge"] and abs(w) > @idle_w ->
            {:error, "unexpected_power: " <> mode}

          true ->
            {:ok, w, reports}
        end

      _ ->
        {:error, "missing_readings"}
    end
  end

  defp watch(ctx, mode, entity, target, started) do
    duration = if mode == "charge", do: 120_000, else: 60_000

    proof = if mode == "normal", do: SunnyBoyIdle.new(ctx.utc.())

    Enum.reduce_while(@sample_ms..duration//@sample_ms, {[], proof}, fn ms, {samples, proof} ->
      # Service latency must not extend the pulse or bunch missed samples together.
      ctx.sleep.(max(0, started + ms - ctx.clock.()))
      refresh? = mode != "normal" and ms < duration and rem(ms, @refresh_ms) == 0

      with :ok <- on_time(ctx.clock.() - started - ms),
           {:ok, w, reports} <- check(ctx, mode, target),
           :ok <- on_time(ctx.clock.() - started - ms),
           :ok <- verify_stop(mode, ms, w),
           :ok <- if(refresh?, do: write(ctx, entity, target), else: :ok) do
        proof = if proof, do: observe_idle(ctx, proof, reports)
        {:cont, {[{ms, w} | samples], proof}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {_, %{confirmed?: false}} -> {:error, "idle_unconfirmed"}
      {samples, _} -> {:ok, samples}
    end
  end

  defp observe_idle(ctx, proof, reports) do
    if ctx.available?.() do
      SunnyBoyIdle.observe(proof, ctx.entities, reports, ctx.utc.())
    else
      SunnyBoyIdle.new(ctx.utc.())
    end
  end

  defp on_time(late) when late < @sample_ms, do: :ok
  defp on_time(_), do: {:error, "missed_sample"}

  # Allow the meter to catch up with the explicit zero, not a whole minute.
  defp verify_stop("normal", ms, w) when ms >= 16_000 and w != 0, do: {:error, "idle_unconfirmed"}
  defp verify_stop(_, _, _), do: :ok

  defp judge(ctx, mode, samples, result) do
    from = if mode == "charge", do: 90_000, else: 40_000
    judged = for {ms, w} <- samples, ms >= from, do: w
    low = Enum.min(judged)
    high = Enum.max(judged)

    result =
      Map.merge(result, %{
        (mode <> "_min_w") => min(result[mode <> "_min_w"] || low, low),
        (mode <> "_max_w") => max(result[mode <> "_max_w"] || high, high)
      })

    result =
      if mode == "charge" do
        first = Enum.find_value(Enum.reverse(samples), fn {ms, w} -> if w > 0, do: ms end)
        peak = Enum.max_by(samples, &elem(&1, 1)) |> elem(1)
        ctx.log.("SBSE charge first_ms=#{inspect(first)} peak_w=#{peak} judged_w=#{low}..#{high}")
        Map.merge(result, %{"charge_first_ms" => first, "charge_peak_w" => peak})
      else
        result
      end

    reason =
      cond do
        mode == "charge" and is_nil(result["charge_first_ms"]) -> "no_charge_response"
        mode == "charge" and low <= @idle_w -> "charge_not_sustained"
        mode == "discharge" and high >= -@idle_w -> "mode_not_followed: discharge"
        true -> nil
      end

    if reason do
      {:halt, Map.merge(result, %{mode => "failed", "reason" => reason})}
    else
      {:cont, Map.put(result, mode, "ok")}
    end
  end

  defp restore(ctx, normal) do
    with :ok <- write(ctx, normal, 0) do
      started = ctx.clock.()

      Enum.reduce_while(1..10, SunnyBoyIdle.new(ctx.utc.()), fn n, proof ->
        ctx.sleep.(max(0, started + n * @sample_ms - ctx.clock.()))

        case observe_idle(ctx, proof, ctx.reports.()) do
          %{confirmed?: true} -> {:halt, :ok}
          next -> {:cont, next}
        end
      end)
    end
    |> case do
      :ok -> :ok
      _ -> :error
    end
  end
end
