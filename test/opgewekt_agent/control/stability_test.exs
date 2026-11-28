defmodule OpgewektAgent.Control.StabilityTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Control.Stability

  @t0 ~U[2026-11-28 21:00:00Z]
  @quarter ~U[2026-11-28 21:00:00Z]

  defp d(mode, reason \\ "plan", edge \\ :following_plan),
    do: %{mode: mode, reason: reason, edge_mode: edge}

  defp at(s), do: DateTime.add(@t0, s)

  test "steps down at once, steps up only after two minutes" do
    {_, st} = Stability.stabilize(%Stability{}, d("hold_discharge"), @quarter, at(0))

    assert {%{mode: "normal"}, st} =
             Stability.stabilize(st, d("normal", "peak_guard"), @quarter, at(10))

    assert {%{mode: "normal", reason: "steady"}, st} =
             Stability.stabilize(st, d("hold_discharge"), @quarter, at(60))

    assert {%{mode: "hold_discharge"}, _} =
             Stability.stabilize(st, d("hold_discharge"), @quarter, at(140))
  end

  test "no charging back in a quarter hour where the peak guard stepped in" do
    {_, st} = Stability.stabilize(%Stability{}, d("charge"), @quarter, at(0))
    {_, st} = Stability.stabilize(st, d("hold_discharge", "peak_guard"), @quarter, at(10))

    assert {%{mode: "hold_discharge"}, st} =
             Stability.stabilize(st, d("charge"), @quarter, at(400))

    # The next quarter hour may charge again
    assert {%{mode: "charge"}, _} =
             Stability.stabilize(st, d("charge"), DateTime.add(@quarter, 900), at(910))
  end

  test "fallback and safe_stop go to normal at once" do
    {_, st} = Stability.stabilize(%Stability{}, d("normal"), @quarter, at(0))
    {_, st} = Stability.stabilize(st, d("hold_discharge"), @quarter, at(200))

    assert {%{mode: "normal"}, _} =
             Stability.stabilize(st, d("normal", "no_plan", :fallback), @quarter, at(205))
  end

  test "the load estimate is the highest settled reading of the last minute" do
    {_, st} = Stability.stabilize(%Stability{}, d("hold_discharge"), @quarter, at(0))
    st = Stability.observe(st, 9_000, at(10))
    # Settling: ignored
    assert Stability.idle_estimate(st, 9_000) == 9_000

    st =
      st
      |> Stability.observe(4_600, at(40))
      |> Stability.observe(4_700, at(50))
      |> Stability.observe(4_500, at(60))

    assert Stability.idle_estimate(st, 4_500) == 4_700
    st = Stability.observe(st, 1_200, at(115))
    assert Stability.idle_estimate(st, 1_200) == 4_500
  end
end
