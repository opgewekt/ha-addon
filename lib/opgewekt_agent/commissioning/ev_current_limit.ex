defmodule OpgewektAgent.Commissioning.EvCurrentLimit do
  @moduledoc """
  The `ev_current_limit` commissioning test (brief 13.6): with the car
  charging, set a lower current, check that the car follows, and set the
  original current back.

  A car that is plugged in but doesn't charge is started through
  `charge_switch` (when mapped) and stopped again after the test, so it is
  left as it was; it has `:start_wait_ms` (90 s) to start charging. A car
  that already charges is never stopped.

  Charging is the `status` `charging` or `starting` (any case). A status
  the box doesn't know (a charger's own word or code) leaves it to the
  current: at least 1 A is charging. Without a status the current tells.

  The test current is the charger's minimum, or 2 A above it when the
  current is already at the minimum. The car has `:wait_ms` (2 minutes:
  cloud integrations such as Tessie are slow) to draw within 1 A of it,
  read every `:sample_ms`.

  Options: `:set_number` (`fn entity, value -> :ok | {:error, _}`),
  `:switch` (`fn entity, on? -> :ok | {:error, _}`), `:state_fun`,
  `:sleep`, `:wait_ms`, `:sample_ms`, `:start_wait_ms`.

  Result (flat): `original_a`, `test_a`, `observed_a`, `seconds`,
  `started` (the test started the session), or a `reason`:
  `no_current_limit`, `no_current_reading`, `not_plugged`, `car_full`,
  `not_charging` (no `charge_switch` to start it), `would_not_start`,
  `start_failed`, `not_followed`, `set_failed`; failures before the test
  current also carry the charger's `status`.
  """

  @charging ~w(charging starting)
  @unplugged ~w(disconnected unplugged not_connected)
  # Words a status sensor may use that say the car doesn't charge
  @not_charging ~w(stopped paused suspended waiting ready idle complete connected available) ++
                  @unplugged

  @doc "The current-limit entity and what is needed to read the car, or an error."
  def prepare(run) do
    entities = get_in(run, ["asset", "entities"]) || %{}

    cond do
      not is_map(entities["current_limit"]) -> {:error, "no_current_limit"}
      not is_map(entities["current"]) -> {:error, "no_current_reading"}
      true -> {:ok, entities["current_limit"]["entity_id"]}
    end
  end

  @spec run(map(), keyword()) :: {String.t(), map()}
  def run(run, opts) do
    opts = Keyword.merge([wait_ms: 120_000, sample_ms: 5_000], opts)
    entities = get_in(run, ["asset", "entities"]) || %{}
    specs = get_in(run, ["asset", "specs"]) || %{}
    min_a = specs["min_current_a"] || 6
    max_a = specs["max_current_a"] || 16

    opts = Keyword.put_new(opts, :start_wait_ms, 90_000)

    with {:ok, limit_entity} <- prepare(run),
         {:ok, original} <- number(entities["current_limit"], opts),
         {:ok, started?} <- ensure_charging(entities, opts) do
      test_a = if original - min_a >= 2, do: round(min_a), else: round(min(min_a + 2, max_a))

      try do
        case opts[:set_number].(limit_entity, test_a) do
          :ok -> watch(entities["current"], test_a, original, opts)
          {:error, _} -> {"failed", %{"reason" => "set_failed"}}
        end
      after
        # Whatever happened, the original current again, and a session the
        # test started stopped
        opts[:set_number].(limit_entity, round(original))
        if started?, do: opts[:switch].(entities["charge_switch"]["entity_id"], false)
      end
      |> then(fn {outcome, result} -> {outcome, Map.put(result, "started", started?)} end)
    else
      {:error, reason} -> {"failed", %{"reason" => reason}}
      {:error, reason, status} -> {"failed", %{"reason" => reason, "status" => status}}
    end
  end

  @doc """
  The `charge_switch` entity the test will turn on (and off again
  afterwards) because the car is plugged in but doesn't charge, or nil.
  """
  def start_switch(run, state_fun) do
    entities = get_in(run, ["asset", "entities"]) || %{}

    with %{"entity_id" => switch} <- entities["charge_switch"],
         false <- charging?(entities, state_fun),
         true <- plugged?(entities, state_fun) and not full?(entities, state_fun) do
      switch
    else
      _ -> nil
    end
  end

  # {:ok, started?}: the car charges, or was started by the test
  defp ensure_charging(entities, opts) do
    state_fun = opts[:state_fun]
    status = status(entities, state_fun)

    cond do
      charging?(entities, state_fun) ->
        {:ok, false}

      not plugged?(entities, state_fun) ->
        {:error, "not_plugged", status}

      full?(entities, state_fun) ->
        {:error, "car_full", status}

      not is_map(entities["charge_switch"]) ->
        {:error, "not_charging", status}

      true ->
        start(entities, opts)
    end
  end

  defp start(entities, opts) do
    switch = entities["charge_switch"]["entity_id"]

    case opts[:switch].(switch, true) do
      :ok ->
        attempts = max(div(opts[:start_wait_ms], opts[:sample_ms]), 1)

        started? =
          Enum.any?(1..attempts, fn _attempt ->
            opts[:sleep].(opts[:sample_ms])
            charging?(entities, opts[:state_fun])
          end)

        if started? do
          {:ok, true}
        else
          opts[:switch].(switch, false)
          {:error, "would_not_start", status(entities, opts[:state_fun])}
        end

      {:error, _} ->
        {:error, "start_failed", status(entities, opts[:state_fun])}
    end
  end

  defp status(entities, state_fun) do
    with %{"entity_id" => id} <- entities["status"],
         %{"state" => status} when is_binary(status) <- state_fun.(id) do
      status
    else
      _ -> nil
    end
  end

  defp charging?(entities, state_fun) do
    status = entities |> status(state_fun) |> normalize()

    cond do
      status in @charging -> true
      status in @not_charging -> false
      # Unknown or no status: the current tells
      true -> drawing?(entities, state_fun)
    end
  end

  defp drawing?(entities, state_fun) do
    case number(entities["current"], state_fun: state_fun) do
      {:ok, amps} -> amps >= 1
      _ -> false
    end
  end

  # With `connected` mapped it decides; otherwise the status, and a car
  # without a known unplugged status counts as plugged in
  defp plugged?(entities, state_fun) do
    case entities["connected"] do
      %{} = mapping -> OpgewektAgent.Control.connected(%{state_fun: state_fun}, mapping)
      nil -> normalize(status(entities, state_fun)) not in @unplugged
    end
  end

  defp full?(entities, state_fun), do: normalize(status(entities, state_fun)) == "complete"

  defp normalize(nil), do: nil
  defp normalize(status), do: status |> String.trim() |> String.downcase()

  defp number(%{"entity_ids" => _} = mapping, opts),
    do: OpgewektAgent.HA.Reading.combined(mapping, opts[:state_fun])

  defp number(%{"entity_id" => id}, opts) do
    with %{"state" => value} <- opts[:state_fun].(id),
         {number, _} <- Float.parse(value) do
      {:ok, number}
    else
      _ -> {:error, "no_current_limit"}
    end
  end

  defp number(_mapping, _opts), do: {:error, "no_current_limit"}

  defp watch(current, test_a, original, opts) do
    attempts = max(div(opts[:wait_ms], opts[:sample_ms]), 1)

    Enum.reduce_while(1..attempts, nil, fn attempt, _last ->
      opts[:sleep].(opts[:sample_ms])

      case number(current, opts) do
        {:ok, observed} when abs(observed - test_a) <= 1 ->
          {:halt,
           {"passed",
            %{
              "original_a" => original,
              "test_a" => test_a,
              "observed_a" => observed,
              "seconds" => div(attempt * opts[:sample_ms], 1000)
            }}}

        {:ok, observed} ->
          {:cont, observed}

        _ ->
          {:cont, nil}
      end
    end)
    |> case do
      {"passed", _} = passed ->
        passed

      last ->
        {"failed",
         %{
           "reason" => "not_followed",
           "original_a" => original,
           "test_a" => test_a,
           "observed_a" => last
         }}
    end
  end
end
