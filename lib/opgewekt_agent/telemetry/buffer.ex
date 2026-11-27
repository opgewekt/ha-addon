defmodule OpgewektAgent.Telemetry.Buffer do
  @moduledoc """
  The telemetry buffer on disk, in `<data dir>/telemetry/`, so neither an
  outage nor a restart loses samples:

    * `journal.jsonl` - the samples of the current minute, one line per
      10-second slot, appended as they are taken (a power cut loses at most
      the line being written)
    * `seg-<sealed at, ms>-<count>.json` - one file per minute, written
      atomically when the minute is sealed
    * `inflight.json` - the batch being sent: its `batch_id`, its samples
      and the segments it came from. It stays until the platform answered,
      so a resend (after a lost reply or a restart) uses the same
      `batch_id` and the platform stores it once

  A batch is built from the oldest segments, at most `max_batch` samples.
  The inflight file is written before those segments are deleted; after a
  crash in between, `open/2` deletes the segments the inflight batch
  already holds.

  Segments older than `max_age_s` (24 hours) and the oldest beyond
  `max_samples` are dropped when a minute is sealed.

  A plain struct with functions, used by `OpgewektAgent.Telemetry`.
  """

  require Logger

  defstruct [
    :dir,
    journal: [],
    segments: [],
    inflight: nil,
    max_age_s: 24 * 3_600,
    max_samples: 1_000_000
  ]

  @type t :: %__MODULE__{}

  @journal "journal.jsonl"
  @inflight "inflight.json"

  @doc """
  Opens the buffer in `dir`, reading what a previous run left. Options:
  `:max_age_s`, `:max_samples`.
  """
  @spec open(Path.t(), keyword()) :: t()
  def open(dir, opts \\ []) do
    File.mkdir_p!(dir)
    inflight = read_json(Path.join(dir, @inflight))

    # Segments the inflight batch already holds (a crash between writing
    # the batch and deleting its segments)
    for name <- (inflight && inflight["segments"]) || [], do: File.rm(Path.join(dir, name))

    buffer = %__MODULE__{
      dir: dir,
      inflight: inflight,
      segments: list_segments(dir),
      journal: read_journal(Path.join(dir, @journal))
    }

    struct!(buffer, Keyword.take(opts, [:max_age_s, :max_samples]))
  end

  @doc "Adds the samples of one slot to the journal."
  @spec append(t(), [map()]) :: t()
  def append(buffer, []), do: buffer

  def append(buffer, samples) do
    case File.write(Path.join(buffer.dir, @journal), [JSON.encode!(samples), ?\n], [:append]) do
      :ok -> :ok
      {:error, reason} -> Logger.error("Can't write the telemetry journal: #{inspect(reason)}")
    end

    # Newest first; reversed when sealed
    %{buffer | journal: Enum.reverse(samples, buffer.journal)}
  end

  @doc """
  Turns the journal into a segment and drops what is too old or too much.
  Returns the buffer and the number of samples dropped.
  """
  @spec seal(t(), DateTime.t()) :: {t(), non_neg_integer()}
  def seal(buffer, now) do
    buffer =
      case buffer.journal do
        [] ->
          buffer

        journal ->
          samples = Enum.reverse(journal)
          name = "seg-#{DateTime.to_unix(now, :millisecond)}-#{length(samples)}.json"

          case write_atomic(Path.join(buffer.dir, name), %{"samples" => samples}) do
            :ok ->
              File.rm(Path.join(buffer.dir, @journal))
              %{buffer | journal: [], segments: buffer.segments ++ [{name, length(samples)}]}

            {:error, reason} ->
              # Kept in the journal; sealed with the next minute
              Logger.error("Can't write a telemetry segment: #{inspect(reason)}")
              buffer
          end
      end

    prune(buffer, now)
  end

  defp prune(buffer, now) do
    oldest_ms = DateTime.to_unix(now, :millisecond) - buffer.max_age_s * 1_000
    {old, kept} = Enum.split_while(buffer.segments, &(sealed_at(&1) < oldest_ms))
    {too_many, kept} = drop_beyond(kept, buffer.max_samples - inflight_count(buffer))
    dropped = old ++ too_many

    for {name, _count} <- dropped, do: File.rm(Path.join(buffer.dir, name))
    {%{buffer | segments: kept}, dropped |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
  end

  # Drops the oldest segments until at most `max` samples remain
  defp drop_beyond(segments, max) do
    total = segments |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    Enum.reduce(segments, {[], [], total}, fn
      segment, {dropped, kept, total} when total > max ->
        {[segment | dropped], kept, total - elem(segment, 1)}

      segment, {dropped, kept, total} ->
        {dropped, [segment | kept], total}
    end)
    |> then(fn {dropped, kept, _total} -> {Enum.reverse(dropped), Enum.reverse(kept)} end)
  end

  @doc """
  The batch to send: the inflight batch if there is one (resent with the
  same id), else a new one from the oldest segments. `:empty` when there
  is nothing sealed.
  """
  @spec checkout(t(), pos_integer()) :: {:ok, map(), t()} | :empty
  def checkout(%{inflight: %{"batch_id" => _} = batch} = buffer, _max),
    do: {:ok, payload(batch), buffer}

  def checkout(%{segments: []}, _max), do: :empty

  def checkout(buffer, max) do
    {taken, rest} = take_segments(buffer.segments, max)
    samples = Enum.flat_map(taken, fn {name, _} -> read_segment(buffer.dir, name) end)

    batch = %{
      "batch_id" => OpgewektAgent.UUID.generate(),
      "samples" => samples,
      "segments" => Enum.map(taken, &elem(&1, 0))
    }

    case write_atomic(Path.join(buffer.dir, @inflight), batch) do
      :ok ->
        for {name, _} <- taken, do: File.rm(Path.join(buffer.dir, name))
        {:ok, payload(batch), %{buffer | inflight: batch, segments: rest}}

      {:error, reason} ->
        Logger.error("Can't write the telemetry batch: #{inspect(reason)}")
        :empty
    end
  end

  # At least one segment; more while they fit in `max` samples
  defp take_segments([first | rest], max), do: take_more(rest, [first], elem(first, 1), max)

  defp take_more([{_, count} = segment | rest], taken, total, max) when total + count <= max,
    do: take_more(rest, [segment | taken], total + count, max)

  defp take_more(rest, taken, _total, _max), do: {Enum.reverse(taken), rest}

  defp payload(batch), do: Map.take(batch, ["batch_id", "samples"])

  @doc "The platform answered the inflight batch: it is done."
  @spec ack(t(), String.t()) :: t()
  def ack(%{inflight: %{"batch_id" => batch_id}} = buffer, batch_id) do
    File.rm(Path.join(buffer.dir, @inflight))
    %{buffer | inflight: nil}
  end

  def ack(buffer, _batch_id), do: buffer

  @doc "Samples waiting to be sent (journal, segments and inflight)."
  @spec count(t()) :: non_neg_integer()
  def count(buffer) do
    length(buffer.journal) + inflight_count(buffer) +
      (buffer.segments |> Enum.map(&elem(&1, 1)) |> Enum.sum())
  end

  @doc "Whether there is a sealed batch or segment to send."
  def sendable?(buffer), do: buffer.inflight != nil or buffer.segments != []

  @doc "Deletes everything (the box was released)."
  @spec clear(t()) :: t()
  def clear(buffer) do
    File.rm_rf!(buffer.dir)
    File.mkdir_p!(buffer.dir)
    %{buffer | journal: [], segments: [], inflight: nil}
  end

  defp inflight_count(%{inflight: %{"samples" => samples}}), do: length(samples)
  defp inflight_count(_buffer), do: 0

  ## Files

  defp list_segments(dir) do
    dir
    |> File.ls!()
    |> Enum.flat_map(fn name ->
      case Regex.run(~r/^seg-(\d+)-(\d+)\.json$/, name) do
        [_, at, count] -> [{String.to_integer(at), name, String.to_integer(count)}]
        nil -> []
      end
    end)
    |> Enum.sort()
    |> Enum.map(fn {_at, name, count} -> {name, count} end)
  end

  defp sealed_at({name, _count}) do
    [_, at, _] = Regex.run(~r/^seg-(\d+)-(\d+)\.json$/, name)
    String.to_integer(at)
  end

  defp read_segment(dir, name) do
    case read_json(Path.join(dir, name)) do
      %{"samples" => samples} when is_list(samples) -> samples
      _ -> []
    end
  end

  # Newest first, like the in-memory journal. A line cut off by a power
  # cut is skipped.
  defp read_journal(path) do
    case File.read(path) do
      {:ok, data} ->
        data
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case JSON.decode(line) do
            {:ok, samples} when is_list(samples) -> samples
            _ -> []
          end
        end)
        |> Enum.reverse()

      {:error, _} ->
        []
    end
  end

  defp read_json(path) do
    with {:ok, data} <- File.read(path),
         {:ok, value} <- JSON.decode(data) do
      value
    else
      {:error, :enoent} ->
        nil

      _ ->
        Logger.error("Ignoring unreadable telemetry file #{Path.basename(path)}")
        File.rm(path)
        nil
    end
  end

  defp write_atomic(path, value) do
    tmp = path <> ".tmp"

    with {:ok, file} <- File.open(tmp, [:write, :binary]),
         :ok <- IO.binwrite(file, JSON.encode!(value)),
         :ok <- :file.sync(file),
         :ok <- File.close(file) do
      File.rename(tmp, path)
    end
  end
end
