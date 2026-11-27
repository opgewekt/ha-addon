defmodule OpgewektAgent.Platform.Outbox do
  @moduledoc """
  What the box does with the platform's answer to a `telemetry` batch or an
  `events` message (box protocol, sections 4.3 and 4.4). Pure.

    * `:delivered` - stored (also as a duplicate, or with some samples or
      events rejected: rejected ones are never retried)
    * `{:retry_in, ms}` - `rate_limited`: send the same batch again later
    * `:hold` - `not_claimed`: keep it until the box is linked
    * `{:dropped, reason}` - refused as a whole (`invalid_payload`,
      `batch_too_large`, `too_many_events`): sending it again won't help
  """

  @channels ~w(telemetry events)

  @doc "The channels, in the order they are sent."
  def channels, do: @channels

  @doc "The payload to push for a checked-out item."
  def payload("telemetry", batch), do: batch
  def payload("events", events), do: %{"events" => events}

  @doc "The id the item is acknowledged with."
  def id("telemetry", %{"batch_id" => batch_id}), do: batch_id
  def id("events", events), do: Enum.map(events, & &1["event_id"])

  @doc "The outcome of a reply."
  @spec outcome(String.t(), {:ok | :error, map()}) ::
          :delivered | {:retry_in, pos_integer()} | :hold | {:dropped, String.t()}
  def outcome(_channel, {:ok, _response}), do: :delivered

  def outcome("telemetry", {:error, %{"reason" => "rate_limited"} = error}) do
    seconds = error["retry_after_s"]
    {:retry_in, if(is_integer(seconds) and seconds > 0, do: seconds, else: 5) * 1_000}
  end

  def outcome(_channel, {:error, %{"reason" => "not_claimed"}}), do: :hold
  def outcome(_channel, {:error, %{"reason" => reason}}), do: {:dropped, to_string(reason)}
  def outcome(_channel, _reply), do: {:dropped, "unexpected reply"}

  @doc "A log line for rejected samples or events in a delivered reply, or nil."
  def rejections("telemetry", {:ok, %{"rejected" => [_ | _] = rejected}}),
    do: "The platform rejected #{length(rejected)} samples: #{summary(rejected)}"

  def rejections("events", {:ok, %{"rejected" => [_ | _] = rejected}}),
    do: "The platform rejected #{length(rejected)} events: #{inspect(Enum.take(rejected, 3))}"

  def rejections(_channel, _reply), do: nil

  defp summary(rejected) do
    rejected
    |> Enum.frequencies_by(fn [_index, reason] -> reason end)
    |> Enum.map_join(", ", fn {reason, count} -> "#{reason} (#{count})" end)
  end
end
