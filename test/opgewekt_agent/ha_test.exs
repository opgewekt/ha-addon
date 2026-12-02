defmodule OpgewektAgent.HATest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.HA

  # Home Assistant rejects a command whose id isn't higher than the ones
  # before it ("Identifier values have to increase"), which left the box
  # without the registries and with a stale inventory
  test "the commands after authenticating go out with increasing ids" do
    ids = Enum.map(HA.connect_commands(), & &1["id"])

    assert ids == Enum.sort(ids)
    assert ids == Enum.uniq(ids)
  end

  test "the registries are read after subscribing to their changes" do
    types = Enum.map(HA.connect_commands(), &(&1["type"] <> ":" <> (&1["event_type"] || "")))

    assert Enum.find_index(types, &(&1 == "subscribe_events:entity_registry_updated")) <
             Enum.find_index(types, &(&1 == "config/entity_registry/list:"))
  end
end
