defmodule OpgewektAgent.Status do
  @moduledoc """
  What the status page shows: the connection, the claim code while the box
  isn't linked, the installation, the config and plan versions and the last
  problem. Updated by the other processes; never holds secrets.
  """
  use Agent

  @initial %{
    connection: :starting,
    problem: nil,
    claim: nil,
    site_id: nil,
    box_id: nil,
    name: nil,
    hardware_id: nil,
    config_version: nil,
    plan_version: nil,
    plan_expires_at: nil,
    control: "off",
    home_assistant: nil,
    ha_version: nil,
    telemetry_waiting: 0,
    telemetry_sent_at: nil,
    edge_mode: nil,
    battery_mode: nil,
    battery_reason: nil,
    quarter_import_wh: nil,
    quarter_limit_wh: nil,
    ev: nil
  }

  def start_link(opts),
    do: Agent.start_link(fn -> @initial end, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Merges `changes` into the status."
  def update(server \\ __MODULE__, changes) when is_map(changes),
    do: Agent.update(server, &Map.merge(&1, changes))

  @doc "The current status."
  def get(server \\ __MODULE__), do: Agent.get(server, & &1)
end
