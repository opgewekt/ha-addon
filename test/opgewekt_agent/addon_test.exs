defmodule OpgewektAgent.AddonTest do
  use ExUnit.Case, async: true

  # Home Assistant shows and updates by the version in config.yaml; the
  # agent reports its own. They must not drift apart.
  test "the add-on version equals the agent version" do
    config = File.read!(Path.expand("../../addon/config.yaml", __DIR__))
    assert [_, version] = Regex.run(~r/^version: "([^"]+)"$/m, config)
    assert version == Mix.Project.config()[:version]
  end
end
