defmodule OpgewektAgent.Telemetry.BufferTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Telemetry.Buffer

  @moduletag :tmp_dir

  defp samples(n, metric \\ "power"),
    do:
      for(
        i <- 1..n,
        do: %{"metric" => metric, "ts" => "2026-11-27T14:00:00Z", "value" => i * 1.0}
      )

  defp at(minutes), do: DateTime.add(~U[2026-11-27 14:00:00Z], minutes, :minute)

  test "journal, seal, checkout and ack", %{tmp_dir: dir} do
    buffer =
      dir |> Buffer.open() |> Buffer.append(samples(2)) |> Buffer.append(samples(1, "soc"))

    assert Buffer.count(buffer) == 3
    refute Buffer.sendable?(buffer)
    assert Buffer.checkout(buffer, 5_000) == :empty

    {buffer, 0} = Buffer.seal(buffer, at(1))
    assert Buffer.sendable?(buffer)
    assert {:ok, %{"batch_id" => id, "samples" => sent}, buffer} = Buffer.checkout(buffer, 5_000)
    assert Enum.map(sent, & &1["metric"]) == ["power", "power", "soc"]

    # Until acknowledged, the same batch
    assert {:ok, %{"batch_id" => ^id}, buffer} = Buffer.checkout(buffer, 5_000)
    assert Buffer.count(buffer) == 3

    buffer = Buffer.ack(buffer, "another-id")
    assert Buffer.count(buffer) == 3
    buffer = Buffer.ack(buffer, id)
    assert Buffer.count(buffer) == 0
    assert File.ls!(dir) == []
  end

  test "a restart keeps the journal, the segments and the inflight batch", %{tmp_dir: dir} do
    buffer = Buffer.open(dir) |> Buffer.append(samples(3))
    {buffer, _} = Buffer.seal(buffer, at(1))
    {:ok, %{"batch_id" => id}, buffer} = Buffer.checkout(buffer, 5_000)
    buffer = Buffer.append(buffer, samples(2))
    {buffer, _} = Buffer.seal(buffer, at(2))
    _buffer = Buffer.append(buffer, samples(1, "soc"))

    again = Buffer.open(dir)
    assert Buffer.count(again) == 6

    assert {:ok, %{"batch_id" => ^id, "samples" => [_, _, _]}, again} =
             Buffer.checkout(again, 5_000)

    again = Buffer.ack(again, id)
    {again, _} = Buffer.seal(again, at(3))
    assert {:ok, %{"samples" => [_, _, %{"metric" => "soc"}]}, _} = Buffer.checkout(again, 5_000)
  end

  test "segments a crash left next to their inflight batch are not sent twice",
       %{tmp_dir: dir} do
    buffer = Buffer.open(dir) |> Buffer.append(samples(3))
    {buffer, _} = Buffer.seal(buffer, at(1))
    [{segment, _}] = buffer.segments
    copy = File.read!(Path.join(dir, segment))
    {:ok, _batch, _buffer} = Buffer.checkout(buffer, 5_000)

    # The crash: the segment is still there
    File.write!(Path.join(dir, segment), copy)

    again = Buffer.open(dir)
    assert again.segments == []
    assert Buffer.count(again) == 3
  end

  test "a cut-off journal line is skipped", %{tmp_dir: dir} do
    Buffer.open(dir) |> Buffer.append(samples(2))
    File.write!(Path.join(dir, "journal.jsonl"), ~s([{"metric":"po), [:append])
    assert Buffer.count(Buffer.open(dir)) == 2
  end

  test "batches combine the oldest segments up to the maximum", %{tmp_dir: dir} do
    buffer =
      Enum.reduce(1..5, Buffer.open(dir), fn minute, buffer ->
        {buffer, _} = buffer |> Buffer.append(samples(40)) |> Buffer.seal(at(minute))
        buffer
      end)

    {:ok, %{"batch_id" => first, "samples" => batch}, buffer} = Buffer.checkout(buffer, 100)
    assert length(batch) == 80
    buffer = Buffer.ack(buffer, first)
    {:ok, %{"samples" => batch}, buffer} = Buffer.checkout(buffer, 100)
    assert length(batch) == 80
    assert Buffer.count(buffer) == 120
  end

  test "drops segments older than the maximum age, and the oldest beyond the maximum count",
       %{tmp_dir: dir} do
    buffer = Buffer.open(dir, max_age_s: 3_600, max_samples: 25)
    {buffer, 0} = buffer |> Buffer.append(samples(10)) |> Buffer.seal(at(0))
    {buffer, 0} = buffer |> Buffer.append(samples(10)) |> Buffer.seal(at(30))
    {buffer, 10} = buffer |> Buffer.append(samples(10)) |> Buffer.seal(at(61))
    assert Buffer.count(buffer) == 20
    {buffer, 10} = buffer |> Buffer.append(samples(15)) |> Buffer.seal(at(62))
    assert Buffer.count(buffer) == 25
  end

  test "clear deletes everything", %{tmp_dir: dir} do
    buffer = Buffer.open(dir) |> Buffer.append(samples(2))
    {buffer, _} = Buffer.seal(buffer, at(1))
    buffer = Buffer.clear(buffer)
    assert Buffer.count(buffer) == 0
    assert Buffer.count(Buffer.open(dir)) == 0
  end
end
