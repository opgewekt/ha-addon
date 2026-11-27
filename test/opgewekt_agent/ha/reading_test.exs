defmodule OpgewektAgent.HA.ReadingTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA.Reading

  doctest Reading

  test "scales and inverts" do
    assert Reading.value("2.5", %{"scale" => 1000.0, "invert" => false}) == {:ok, 2500.0}
    assert Reading.value("1655", %{"scale" => 1.0, "invert" => true}) == {:ok, -1655.0}
    assert Reading.value(" 72 ", %{}) == {:ok, 72.0}
    assert Reading.value(3, %{"scale" => 2}) == {:ok, 6.0}
  end

  test "missing data is never 0" do
    for state <- ["unavailable", "unknown", "", nil, "Charge battery", "12abc"] do
      assert Reading.value(state, %{"scale" => 1.0}) == :missing, inspect(state)
    end
  end

  test "writing is the inverse of reading" do
    mapping = %{"scale" => 1000.0, "invert" => true}
    assert Reading.to_entity(-2500, mapping) == 2.5
    {:ok, back} = Reading.value("2.5", mapping)
    assert back == -2500.0
  end
end
