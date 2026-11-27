defmodule OpgewektAgent.Platform.OutboxTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Platform.Outbox

  test "outcomes of the platform's replies" do
    assert Outbox.outcome("telemetry", {:ok, %{"inserted" => 3, "duplicate" => true}}) ==
             :delivered

    assert Outbox.outcome("events", {:ok, %{"stored" => 1}}) == :delivered

    assert Outbox.outcome(
             "telemetry",
             {:error, %{"reason" => "rate_limited", "retry_after_s" => 7}}
           ) ==
             {:retry_in, 7_000}

    assert Outbox.outcome("telemetry", {:error, %{"reason" => "not_claimed"}}) == :hold
    assert Outbox.outcome("events", {:error, %{"reason" => "not_claimed"}}) == :hold

    assert Outbox.outcome("telemetry", {:error, %{"reason" => "batch_too_large"}}) ==
             {:dropped, "batch_too_large"}

    assert Outbox.outcome("events", {:error, %{"reason" => "invalid_payload"}}) ==
             {:dropped, "invalid_payload"}
  end

  test "summarises rejected samples" do
    reply = {:ok, %{"rejected" => [[0, "unknown_asset"], [4, "unknown_asset"], [5, "too_old"]]}}
    assert Outbox.rejections("telemetry", reply) =~ "3 samples: "
    assert Outbox.rejections("telemetry", reply) =~ "unknown_asset (2)"
    assert Outbox.rejections("telemetry", {:ok, %{"rejected" => []}}) == nil
  end
end
