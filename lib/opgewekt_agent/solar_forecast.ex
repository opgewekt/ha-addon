defmodule OpgewektAgent.SolarForecast do
  @moduledoc """
  Follows Home Assistant's solar forecast: every 15 minutes (and once Home
  Assistant is connected) it asks for `energy/solar_forecast` and the
  config entries, builds the report (`OpgewektAgent.HA.SolarForecast`) and
  tells `OpgewektAgent.Platform.Link` when it changed. The link sends the
  latest report (`latest/1`) after joining and on every change.

  A failed request keeps the previous report; the next one tries again.
  """
  use GenServer

  require Logger

  alias OpgewektAgent.HA
  alias OpgewektAgent.HA.SolarForecast, as: Report

  @interval_ms 15 * 60 * 1_000
  @retry_ms 30_000

  @doc """
  Options: `:fetch` (a function returning `{:ok, forecast_result,
  config_entries, ha_version}` or `{:error, reason}`; Home Assistant by
  default), `:notify` (where `{:solar_forecast, :changed}` goes, default
  the platform link), `:interval_ms` and `:name`.
  """
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The latest report (`%{hash:, forecasts:}`), or nil before the first."
  @spec latest(GenServer.server()) :: map() | nil
  def latest(server \\ __MODULE__) do
    GenServer.call(server, :latest)
  catch
    :exit, _ -> nil
  end

  @impl true
  def init(opts) do
    state = %{
      fetch: Keyword.get(opts, :fetch, &fetch/0),
      notify: Keyword.get(opts, :notify, OpgewektAgent.Platform.Link),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      report: nil
    }

    send(self(), :poll)
    {:ok, state}
  end

  @impl true
  def handle_call(:latest, _from, state), do: {:reply, state.report, state}

  @impl true
  def handle_info(:poll, state) do
    case state.fetch.() do
      {:ok, result, entries, ha_version} ->
        report = Report.build(result, entries, ha_version)
        Process.send_after(self(), :poll, state.interval_ms)

        if state.report == nil or state.report.hash != report.hash do
          notify(state.notify)
          {:noreply, %{state | report: report}}
        else
          {:noreply, state}
        end

      {:error, :unavailable} ->
        # Home Assistant isn't connected (yet)
        Process.send_after(self(), :poll, @retry_ms)
        {:noreply, state}

      {:error, reason} ->
        Logger.info("Can't read Home Assistant's solar forecast: #{inspect(reason)}")
        Process.send_after(self(), :poll, state.interval_ms)
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp fetch do
    with {:ok, result} <- HA.command(%{"type" => "energy/solar_forecast"}),
         {:ok, entries} <- config_entries() do
      {:ok, result || %{}, entries, HA.version()}
    end
  end

  # Without them the report has no domains, which the platform accepts
  defp config_entries do
    case HA.command(%{"type" => "config_entries/get"}) do
      {:ok, entries} when is_list(entries) -> {:ok, entries}
      _ -> {:ok, []}
    end
  end

  defp notify(nil), do: :ok

  defp notify(target) do
    case GenServer.whereis(target) do
      nil -> :ok
      pid -> send(pid, {:solar_forecast, :changed})
    end
  end
end
