defmodule OpgewektAgent.HA.UpdatesTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA.Updates

  defp state(entity_id, state, attributes),
    do: %{"entity_id" => entity_id, "state" => state, "attributes" => attributes}

  defp states do
    [
      state("update.mosquitto_update", "off", %{
        "title" => "Mosquitto broker",
        "installed_version" => "6.5.1",
        "latest_version" => "6.5.1",
        "in_progress" => false,
        "auto_update" => false,
        "release_url" => "https://github.com/home-assistant/addons/releases",
        "supported_features" => 29
      }),
      state("update.home_assistant_core_update", "on", %{
        "title" => "Home Assistant Core",
        "friendly_name" => "Home Assistant Core Update",
        "installed_version" => "2026.11.1",
        "latest_version" => "2026.11.2",
        "in_progress" => 42,
        "update_percentage" => 42,
        "release_url" => "javascript:alert(1)",
        "supported_features" => 11
      }),
      state("update.restored", "unavailable", %{"friendly_name" => "Restored", "restored" => true}),
      state("sensor.p1_meter_power", "512", %{"unit_of_measurement" => "W"})
    ]
  end

  test "reports every update entity with its versions, sorted by id" do
    registry = %{
      "update.home_assistant_core_update" => %{"platform" => "hassio"},
      "update.mosquitto_update" => %{"platform" => "hassio"}
    }

    %{hash: hash, updates: updates} = Updates.build(states(), registry)

    assert [
             %{
               "entity_id" => "update.home_assistant_core_update",
               "integration" => "hassio",
               "title" => "Home Assistant Core",
               "state" => "on",
               "installed_version" => "2026.11.1",
               "latest_version" => "2026.11.2",
               "in_progress" => true,
               "release_url" => nil,
               "supported_features" => 11
             } = core,
             %{"entity_id" => "update.mosquitto_update", "in_progress" => false} = mqtt,
             %{
               "entity_id" => "update.restored",
               "title" => "Restored",
               "state" => "unavailable",
               "installed_version" => nil,
               "integration" => nil
             }
           ] = updates

    refute Map.has_key?(core, "update_percentage")
    assert mqtt["release_url"] =~ "https://"
    assert byte_size(hash) == 64
  end

  test "the hash ignores order and progress percentages" do
    %{hash: hash} = Updates.build(states())
    %{hash: same} = Updates.build(Enum.reverse(states()))
    assert hash == same

    [mqtt, core | rest] = states()
    core = put_in(core, ["attributes", "update_percentage"], 80)
    assert %{hash: ^hash} = Updates.build([mqtt, core | rest])

    mqtt = put_in(mqtt, ["attributes", "installed_version"], "6.5.2")
    refute Updates.build([mqtt, core | rest]).hash == hash
  end

  test "cuts long texts and cleans odd values" do
    %{updates: [update]} =
      Updates.build([
        state("update.odd", "installing", %{
          "title" => String.duplicate("a", 300),
          "installed_version" => 3,
          "supported_features" => -1
        })
      ])

    assert %{"state" => "unknown", "installed_version" => "3", "supported_features" => 0} = update
    assert String.length(update["title"]) == 255
  end
end
