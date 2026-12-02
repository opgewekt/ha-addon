defmodule OpgewektAgent.HA.InventoryTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA.Inventory

  defp state(entity_id, attributes \\ %{}),
    do: %{"entity_id" => entity_id, "state" => "1", "attributes" => attributes}

  defp states do
    [
      state("sensor.p1_meter_power", %{"device_class" => "power", "unit_of_measurement" => "W"}),
      state("sensor.sma_battery_soc_total", %{
        "device_class" => "battery",
        "unit_of_measurement" => "%"
      }),
      state("sensor.wall_connector_power", %{"unit_of_measurement" => "kW"}),
      state("number.bauffcar_charge_current", %{"unit_of_measurement" => "A"}),
      state("switch.bauffcar_charge"),
      state("select.sma_mode"),
      state("script.opgewekt_battery_normal"),
      state("script.good_night"),
      state("button.inverter_restart"),
      state("sensor.bauffcar_charging", %{
        "device_class" => "enum",
        "options" => ["starting", "charging", "stopped", "complete", "disconnected"]
      }),
      state("sensor.bauffcar_shift_state", %{
        "device_class" => "enum",
        "options" => ["p", "d", "r", "n"]
      }),
      state("sensor.outside_temperature", %{
        "device_class" => "temperature",
        "unit_of_measurement" => "°C"
      }),
      state("binary_sensor.wall_connector_vehicle_connected", %{"device_class" => "plug"}),
      state("binary_sensor.front_door", %{"device_class" => "door"}),
      state("device_tracker.phone"),
      state("person.davy"),
      state("light.kitchen"),
      state("camera.driveway")
    ]
  end

  test "keeps only what energy management can use" do
    %{entities: entities} = Inventory.build(states())

    assert Enum.map(entities, & &1["entity_id"]) == [
             "binary_sensor.wall_connector_vehicle_connected",
             "button.inverter_restart",
             "number.bauffcar_charge_current",
             "script.opgewekt_battery_normal",
             "select.sma_mode",
             "sensor.bauffcar_charging",
             "sensor.p1_meter_power",
             "sensor.sma_battery_soc_total",
             "sensor.wall_connector_power",
             "switch.bauffcar_charge"
           ]
  end

  test "adds the integration and device name from the registries" do
    entity_registry = %{
      "sensor.p1_meter_power" => %{"platform" => "homewizard", "device_id" => "d1"}
    }

    device_registry = %{"d1" => %{"name" => "P1 Meter", "name_by_user" => nil}}

    %{entities: entities} = Inventory.build(states(), entity_registry, device_registry)

    assert %{
             "integration" => "homewizard",
             "device_name" => "P1 Meter",
             "device_class" => "power",
             "unit" => "W",
             "domain" => "sensor"
           } = Enum.find(entities, &(&1["entity_id"] == "sensor.p1_meter_power"))
  end

  test "the same inventory always has the same hash, whatever the order" do
    a = Inventory.build(states())
    b = Inventory.build(Enum.reverse(states()))
    assert a.hash == b.hash
    assert byte_size(a.hash) == 64

    changed = Inventory.build([state("number.new_entity") | states()])
    refute changed.hash == a.hash
  end
end
