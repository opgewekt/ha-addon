defmodule OpgewektAgent do
  @moduledoc """
  The Opgewekt agent: the Home Assistant add-on that connects a home to the
  Opgewekt platform. See `README.md` and the plan in the platform repository,
  `docs/briefs/edge-agent-phase-3.md`.
  """

  @doc "The agent version, as reported to the platform (`agent_version`)."
  def version, do: :opgewekt_agent |> Application.spec(:vsn) |> to_string()

  @doc "The directory with the add-on's persistent state (`/data` in Home Assistant)."
  def data_dir, do: Application.fetch_env!(:opgewekt_agent, :data_dir)
end
