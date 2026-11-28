defmodule OpgewektAgent.Control.Budget do
  @moduledoc """
  The grid import of the current quarter hour, which is what the capacity
  tariff bills: the highest quarter-hour average import of the month.

  Grid power is integrated between readings (import only; export doesn't
  count). At a quarter-hour boundary the budget starts again and the
  finished quarter's average is kept, for logging and events.

  Pure.
  """

  defstruct [:quarter_start, :last_at, used_wh: 0.0, last_quarter: nil, started?: false]

  @type t :: %__MODULE__{}

  @quarter_s 900

  @doc "An empty budget for the quarter hour containing `now`."
  @spec new(DateTime.t()) :: t()
  def new(now), do: %__MODULE__{quarter_start: quarter_start(now), last_at: now}

  @doc "The start of the quarter hour containing `now`."
  def quarter_start(%DateTime{} = now) do
    unix = DateTime.to_unix(now)
    DateTime.from_unix!(unix - rem(unix, @quarter_s))
  end

  @doc """
  Adds the import since the last reading, at `grid_w` (positive = import).
  `nil` (no reading) adds nothing. Rolls over at a quarter-hour boundary;
  the finished quarter is in `last_quarter` as `{start, average_w}`.
  """
  @spec add(t(), number() | nil, DateTime.t()) :: t()
  # The first reading after a (re)start: what this quarter hour imported
  # before is unknown, so it is assumed to have run at the current power,
  # rather than nothing
  def add(%__MODULE__{started?: false} = budget, grid_w, now) when is_number(grid_w) do
    start = quarter_start(now)
    elapsed_h = DateTime.diff(now, start) / 3600

    %__MODULE__{
      quarter_start: start,
      last_at: now,
      used_wh: max(grid_w, 0) * elapsed_h,
      started?: true
    }
  end

  def add(budget, grid_w, now) do
    start = quarter_start(now)

    if DateTime.compare(start, budget.quarter_start) == :gt do
      # The part of the interval before the boundary still belongs to the
      # old quarter
      boundary = start
      old = integrate(budget, grid_w, boundary)
      average = old.used_wh * 4

      %__MODULE__{
        quarter_start: start,
        last_at: boundary,
        used_wh: 0.0,
        last_quarter: {budget.quarter_start, average},
        started?: true
      }
      |> integrate(grid_w, now)
    else
      integrate(budget, grid_w, now)
    end
  end

  defp integrate(budget, grid_w, now) do
    seconds = max(DateTime.diff(now, budget.last_at, :millisecond), 0) / 1000
    # A gap of more than a minute (restart, missing readings) isn't guessed
    added = if is_number(grid_w) and seconds <= 60, do: max(grid_w, 0) * seconds / 3600, else: 0.0
    %{budget | used_wh: budget.used_wh + added, last_at: now}
  end

  @doc "Hours left in the current quarter hour."
  @spec remaining_h(t(), DateTime.t()) :: float()
  def remaining_h(budget, now) do
    left = @quarter_s - DateTime.diff(now, budget.quarter_start)
    max(left, 0) / 3600
  end

  @doc "The quarter hour's budget in Wh for a cap in W, with a small margin."
  def limit_wh(cap_w), do: cap_w / 4 - 40
end
