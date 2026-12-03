defmodule OpgewektAgent.Control.Stability do
  @moduledoc """
  Keeps the battery's mode steady (learned on the trial house: with a 10 s
  loop and lagging readings the mode flipped every 20 s and once charged
  from the grid while the car charged).

  * **Settling:** for 30 s after a mode change the inverter and the meters
    are still catching up; their readings don't count.
  * **Load estimate:** what the grid would carry with the battery idle is
    the highest settled value of the last minute, not the last reading.
  * **Dwell time:** a mode stays at least 2 minutes. Stepping down for the
    cap (charge → hold → normal, so more help from the battery) is always
    allowed at once; stepping up waits.
  * **No charging back in the same quarter hour:** once the peak guard
    stepped down in a quarter hour, the battery doesn't go back to charging
    from the grid in it.
  * Fallback and safe_stop always go to normal at once.
  * Selling (`discharge`) stops at once: it only runs at a power the plan
    gives, so it never stays on after the plan or the charge says stop.

  Pure.
  """

  @settle_s 30
  @dwell_s 120
  @window_s 60

  defstruct mode: nil, since: nil, settle_until: nil, window: [], guarded_quarter: nil

  @type t :: %__MODULE__{}

  # Lower is more help from the battery (safer for the cap)
  @rank %{
    "discharge" => 0,
    "normal" => 1,
    "hold_discharge" => 2,
    "hold_charge" => 2,
    "charge" => 3
  }

  @doc "Adds a reading of the grid with the battery idle, unless it is settling."
  @spec observe(t(), number() | nil, DateTime.t()) :: t()
  def observe(st, idle_w, now) do
    window = Enum.filter(st.window, fn {at, _} -> DateTime.diff(now, at) < @window_s end)

    window =
      if is_number(idle_w) and not settling?(st, now),
        do: [{now, idle_w} | window],
        else: window

    %{st | window: window}
  end

  @doc "The careful estimate: the highest settled reading of the last minute."
  @spec idle_estimate(t(), number() | nil) :: number()
  def idle_estimate(%{window: []}, current), do: current || 0

  def idle_estimate(%{window: window}, _current),
    do: window |> Enum.map(&elem(&1, 1)) |> Enum.max()

  @doc """
  The decision to carry out: the wanted one, or the current mode while it
  must stay (reason `steady`). Records changes.
  """
  @spec stabilize(t(), map(), DateTime.t(), DateTime.t()) :: {map(), t()}
  def stabilize(st, %{mode: mode} = decision, quarter, now) do
    current = st.mode

    cond do
      is_nil(current) or mode == current ->
        {decision, remember(st, mode, now, decision, quarter)}

      decision.edge_mode in [:fallback, :safe_stop] or rank(mode) < rank(current) or
          current == "discharge" ->
        {decision, remember(st, mode, now, decision, quarter)}

      settling?(st, now) or DateTime.diff(now, st.since) < @dwell_s ->
        {%{decision | mode: current, reason: "steady"}, st}

      mode == "charge" and st.guarded_quarter == quarter ->
        {%{decision | mode: current, reason: "steady"}, st}

      true ->
        {decision, remember(st, mode, now, decision, quarter)}
    end
  end

  defp remember(st, mode, now, decision, quarter) do
    st =
      if decision.reason == "peak_guard", do: %{st | guarded_quarter: quarter}, else: st

    if mode == st.mode,
      do: st,
      else: %{st | mode: mode, since: now, settle_until: DateTime.add(now, @settle_s)}
  end

  defp settling?(%{settle_until: nil}, _now), do: false
  defp settling?(%{settle_until: until}, now), do: DateTime.compare(now, until) == :lt

  defp rank(mode), do: Map.get(@rank, mode, 1)
end
