defmodule OpgewektAgent.Application do
  @moduledoc false
  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    Logger.info("Opgewekt agent #{OpgewektAgent.version()} starting")

    case OpgewektAgent.Options.load() do
      {:ok, options} ->
        unless OpgewektAgent.Options.configured?(options),
          do: Logger.warning("No provisioning secret set; enter it in the add-on configuration")

      {:error, message} ->
        Logger.error("Invalid add-on options: #{message}")
    end

    children = [
      OpgewektAgent.Store
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: OpgewektAgent.Supervisor)
  end
end
