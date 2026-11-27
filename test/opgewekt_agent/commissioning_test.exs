defmodule OpgewektAgent.CommissioningTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Commissioning

  defp run(type, entities, specs \\ %{}) do
    %{
      "test_id" => "t1",
      "test_type" => type,
      "asset" => %{"kind" => "grid_meter", "entities" => entities, "specs" => specs}
    }
  end

  @p1 %{
    "power" => %{"entity_id" => "sensor.p1_power", "direction" => "read", "scale" => 1.0},
    "power_l1" => %{"entity_id" => "sensor.p1_l1", "direction" => "read", "scale" => 1.0},
    "energy_import_total" => %{
      "entity_id" => "sensor.p1_import",
      "direction" => "read",
      "scale" => 1000.0
    }
  }

  test "only the reading tests are read-only" do
    assert Commissioning.read_only?("grid_meter_reading")
    assert Commissioning.read_only?("pv_reading")
    refute Commissioning.read_only?("battery_force_charge")
    refute Commissioning.read_only?("export_limit")
  end

  test "samples the power roles through the mapping" do
    states = %{
      "sensor.p1_power" => %{"state" => "2.5"},
      "sensor.p1_l1" => %{"state" => "unavailable"}
    }

    entities = put_in(@p1, ["power", "scale"], 1000.0)

    assert Commissioning.sample(run("grid_meter_reading", entities), &states[&1]) == %{
             "power" => {:ok, 2500.0},
             "power_l1" => :missing
           }
  end

  test "passes when every sample has a plausible value" do
    samples = for w <- [2400.0, -1600.0, 300.0], do: %{"power" => {:ok, w}}

    assert %{
             "status" => "passed",
             "result" => %{"samples" => 3, "min_w" => -1600.0, "max_w" => 2400.0}
           } =
             Commissioning.evaluate(run("grid_meter_reading", @p1), samples)
  end

  test "fails on missing, implausible or unmapped readings" do
    assert %{"status" => "failed", "result" => %{"reason" => "missing_readings"}} =
             Commissioning.evaluate(run("grid_meter_reading", @p1), [
               %{"power" => {:ok, 100.0}},
               %{"power" => :missing}
             ])

    assert %{"status" => "failed", "result" => %{"reason" => "implausible"}} =
             Commissioning.evaluate(run("grid_meter_reading", @p1), [
               %{"power" => {:ok, 250_000.0}}
             ])

    assert %{"status" => "failed", "result" => %{"reason" => "no_power_entity"}} =
             Commissioning.evaluate(run("grid_meter_reading", %{}), [%{}])
  end

  test "solar stays between zero and its peak power" do
    pv =
      run("pv_reading", %{"power" => %{"entity_id" => "sensor.pv", "direction" => "read"}}, %{
        "peak_power_w" => 8000.0
      })

    assert %{"status" => "passed"} =
             Commissioning.evaluate(pv, [%{"power" => {:ok, 0.0}}, %{"power" => {:ok, 7900.0}}])

    assert %{"status" => "failed"} = Commissioning.evaluate(pv, [%{"power" => {:ok, 12_000.0}}])
  end

  describe "battery_reading" do
    @battery %{
      "power_charge" => %{"entity_id" => "sensor.charge", "direction" => "read"},
      "power_discharge" => %{"entity_id" => "sensor.discharge", "direction" => "read"},
      "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"}
    }

    defp battery_run(entities \\ @battery) do
      %{
        "test_id" => "t9",
        "test_type" => "battery_reading",
        "asset" => %{"kind" => "battery", "entities" => entities}
      }
    end

    test "is read-only, and combines charging and discharging into power" do
      assert Commissioning.read_only?("battery_reading")

      states = %{
        "sensor.charge" => %{"state" => "0"},
        "sensor.discharge" => %{"state" => "212"},
        "sensor.soc" => %{"state" => "67"}
      }

      assert Commissioning.sample(battery_run(), &states[&1]) == %{
               "power" => {:ok, -212.0},
               "soc" => {:ok, 67.0}
             }
    end

    test "passes with power and charge in every sample" do
      samples = for w <- [-212.0, 0.0, 1500.0], do: %{"power" => {:ok, w}, "soc" => {:ok, 67.0}}

      assert %{"status" => "passed", "result" => %{"samples" => 3, "soc_pct" => 67.0}} =
               Commissioning.evaluate(battery_run(), samples)
    end

    test "fails without a charge entity, a missing charge or an impossible one" do
      assert %{"result" => %{"reason" => "no_soc_entity"}} =
               Commissioning.evaluate(battery_run(Map.delete(@battery, "soc")), [])

      assert %{"result" => %{"reason" => "missing_readings"}} =
               Commissioning.evaluate(battery_run(), [%{"power" => {:ok, 1.0}, "soc" => :missing}])

      assert %{"result" => %{"reason" => "implausible_soc"}} =
               Commissioning.evaluate(battery_run(), [
                 %{"power" => {:ok, 1.0}, "soc" => {:ok, 140.0}}
               ])
    end
  end
end
