defmodule OpgewektAgent.Commissioning.EvCurrentLimit do
  @moduledoc """
  The `ev_current_limit` commissioning test (brief 13.6): with the car
  charging, set a lower current, check that the car follows, and set the
  original current back. It never starts or stops the session.

  The test current is the charger's minimum, or 2 A above it when the
  current is already at the minimum. The car has `:wait_ms` (2 minutes:
  cloud integrations such as Tessie are slow) to draw within 1 A of it,
  read every `:sample_ms`.

  Options: `:set_number` (`fn entity, value -> :ok | {:error, _}`),
  `:state_fun`, `:sleep`, `:wait_ms`, `:sample_ms`.

  Result (flat): `original_a`, `test_a`, `observed_a`, `seconds`, or a
  `reason`: `no_current_limit`, `no_current_reading`, `not_charging`,
  `not_followed`, `set_failed`.
  """

  @charging ~w(charging starting)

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

    with {:ok, limit_entity} <- prepare(run),
         :ok <- charging(entities, opts),
         {:ok, original} <- number(entities["current_limit"], opts) do
      test_a = if original - min_a >= 2, do: round(min_a), else: round(min(min_a + 2, max_a))

      try do
        case opts[:set_number].(limit_entity, test_a) do
          :ok -> watch(entities["current"], test_a, original, opts)
          {:error, _} -> {"failed", %{"reason" => "set_failed"}}
        end
      after
        # Whatever happened, the original current again
        opts[:set_number].(limit_entity, round(original))
      end
    else
      {:error, reason} -> {"failed", %{"reason" => reason}}
    end
  end

  defp charging(entities, opts) do
    with %{"entity_id" => id} <- entities["status"],
         %{"state" => status} <- opts[:state_fun].(id) do
      if status in @charging, do: :ok, else: {:error, "not_charging"}
    else
      # Without a status, the current tells
      _ -> :ok
    end
  end

  defp number(%{"entity_id" => id}, opts) do
    with %{"state" => value} <- opts[:state_fun].(id),
         {number, _} <- Float.parse(value) do
      {:ok, number}
    else
      _ -> {:error, "no_current_limit"}
    end
  end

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
