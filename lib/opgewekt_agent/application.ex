defmodule OpgewektAgent.Application do
  @moduledoc false
  use Application

  require Logger

  alias OpgewektAgent.{Options, Status, Store}

  @impl true
  def start(_type, _args) do
    Logger.info("Opgewekt agent #{OpgewektAgent.version()} starting")

    children =
      [
        Status,
        Store,
        {Task.Supervisor, name: OpgewektAgent.TaskSupervisor},
        OpgewektAgent.Events,
        OpgewektAgent.HA
      ] ++
        solar_forecast() ++
        telemetry() ++
        control() ++
        status_page() ++
        platform_link()

    Supervisor.start_link(children, strategy: :one_for_one, name: OpgewektAgent.Supervisor)
  end

  defp control do
    if Application.get_env(:opgewekt_agent, :control_loop, true) do
      control =
        case Options.load() do
          {:ok, options} -> options.control
          {:error, _} -> "off"
        end

      [{OpgewektAgent.Control, control: control}]
    else
      []
    end
  end

  defp solar_forecast do
    if Application.get_env(:opgewekt_agent, :solar_forecast, true),
      do: [OpgewektAgent.SolarForecast],
      else: []
  end

  defp telemetry do
    if Application.get_env(:opgewekt_agent, :telemetry, true),
      do: [OpgewektAgent.Telemetry],
      else: []
  end

  defp status_page do
    if Application.get_env(:opgewekt_agent, :status_page, true),
      do: [OpgewektAgent.Status.Page],
      else: []
  end

  # Invalid options: the add-on keeps running, so the status page can say why
  defp platform_link do
    if Application.get_env(:opgewekt_agent, :platform_link, true) do
      case Options.load() do
        {:ok, options} ->
          [{OpgewektAgent.Platform.Link, options: options}]

        {:error, message} ->
          Logger.error("Invalid add-on options: #{message}")
          [{Task, fn -> Status.update(%{connection: :not_configured, problem: message}) end}]
      end
    else
      []
    end
  end
end
