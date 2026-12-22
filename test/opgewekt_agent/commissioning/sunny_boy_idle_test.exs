defmodule OpgewektAgent.Commissioning.SunnyBoyIdleTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Commissioning.SunnyBoyIdle

  @ack ~U[2026-12-22 18:00:00Z]
  @entities %{
    "power_charge" => %{"entity_id" => "sensor.in"},
    "power_discharge" => %{"entity_id" => "sensor.out"}
  }

  test "each leg must advance twice after the stop, independently of polling frequency" do
    proof = SunnyBoyIdle.new(@ack) |> observe(0, 0) |> observe(1, 1) |> observe(1, 1)
    refute proof.confirmed?
    proof = observe(proof, 1, 2)
    refute proof.confirmed?
    assert observe(proof, 2, 3).confirmed?
  end

  test "nonzero, stale, future and missing readings interrupt an idle pair" do
    for {at, value} <- [{2, "10"}, {-16, "0"}, {120, "0"}, {2, "unavailable"}] do
      proof = SunnyBoyIdle.new(@ack) |> observe(1, 1) |> observe(at, 2, value) |> observe(3, 3)
      refute proof.confirmed?
      assert observe(proof, 4, 4).confirmed?
    end
  end

  defp observe(proof, a, b, value \\ "0") do
    reports = %{
      "sensor.in" => %{"state" => value, "last_reported" => iso(a), "last_updated" => iso(-500)},
      "sensor.out" => %{"state" => "0", "last_reported" => iso(b)}
    }

    SunnyBoyIdle.observe(proof, @entities, reports, DateTime.add(@ack, b))
  end

  defp iso(offset), do: DateTime.to_iso8601(DateTime.add(@ack, offset))
end
