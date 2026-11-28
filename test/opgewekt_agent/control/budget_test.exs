defmodule OpgewektAgent.Control.BudgetTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Control.Budget

  test "integrates import over the quarter hour and rolls over" do
    t0 = ~U[2026-11-28 13:00:00Z]
    budget = Budget.new(t0) |> Budget.add(4_000, t0)

    # 4 kW for 10 s steps, export doesn't count
    budget =
      Enum.reduce(1..30, budget, fn i, b -> Budget.add(b, 4_000, DateTime.add(t0, i * 10)) end)

    assert_in_delta budget.used_wh, 333.3, 0.5
    budget = Budget.add(budget, -2_000, DateTime.add(t0, 310))
    assert_in_delta budget.used_wh, 333.3, 0.5
    assert_in_delta Budget.remaining_h(budget, DateTime.add(t0, 300)), 0.1667, 0.001

    # Crossing 13:15: the old quarter is closed with its average
    budget = Budget.add(budget, 3_000, ~U[2026-11-28 13:15:05Z])
    assert {~U[2026-11-28 13:00:00Z], average} = budget.last_quarter
    assert_in_delta average, 1_333, 5
    assert budget.quarter_start == ~U[2026-11-28 13:15:00Z]
    assert_in_delta budget.used_wh, 3_000 * 5 / 3600, 0.1
  end

  test "a long gap isn't guessed" do
    t0 = ~U[2026-11-28 13:00:00Z]
    budget = Budget.new(t0) |> Budget.add(1_000, t0) |> Budget.add(4_000, DateTime.add(t0, 300))
    assert budget.used_wh == 0.0
  end

  test "after a restart mid-quarter, the part before is assumed at the current power" do
    now = ~U[2026-11-28 13:10:00Z]
    budget = Budget.new(now) |> Budget.add(3_000, now)
    assert_in_delta budget.used_wh, 500.0, 0.01
  end

  test "the limit keeps a margin" do
    assert Budget.limit_wh(4_000) == 960
  end
end
