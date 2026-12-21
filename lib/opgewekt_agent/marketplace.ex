defmodule OpgewektAgent.Marketplace do
  @moduledoc """
  Check Home Assistant's Marketplace warning for the connected identity.
  Acceptance requires a separate, explicit administrator request.
  """

  def run(action, command \\ &OpgewektAgent.HA.command/1)

  def run("check", command) do
    case command.(%{"type" => "marketplace/info"}) do
      {:ok, %{"warning_accepted" => true}} -> "accepted"
      {:ok, %{"warning_accepted" => false}} -> "required"
      _ -> "unavailable"
    end
  end

  def run("accept", command) do
    with {:ok, _} <- command.(%{"type" => "marketplace/warning/accept"}),
         "accepted" <- run("check", command) do
      "accepted"
    else
      _ -> "unavailable"
    end
  end
end
