defmodule OpgewektAgent.EventsTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Events, Store}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, data_dir: dir, name: nil})

    start = fn opts ->
      start_supervised!({Events, [store: store, name: nil, notify: self()] ++ opts},
        id: make_ref()
      )
    end

    %{store: store, start: start}
  end

  test "records agent_started, then other events, and tells the link", c do
    events = c.start.([])
    assert_receive {:outbox_ready, "events"}
    :ok = Events.record(events, "entity_unavailable", %{"entity_id" => "sensor.x"}, "warning")
    assert_receive {:outbox_ready, "events"}

    assert [
             %{"kind" => "agent_started", "payload" => %{"version" => _}, "severity" => "info"},
             %{
               "kind" => "entity_unavailable",
               "severity" => "warning",
               "event_id" => <<_::binary-36>>,
               "occurred_at" => at
             }
           ] = Events.checkout(events, 100)

    assert {:ok, _, 0} = DateTime.from_iso8601(at)
  end

  test "keeps events until acknowledged, across restarts", %{store: store} = c do
    events = c.start.(started: false)
    for i <- 1..5, do: Events.record(events, "kind_#{i}")
    batch = Events.checkout(events, 3)
    assert Enum.map(batch, & &1["kind"]) == ["kind_1", "kind_2", "kind_3"]

    # Unacknowledged: the same again
    assert Events.checkout(events, 3) == batch
    assert Events.ack(events, Enum.map(batch, & &1["event_id"])) == true
    assert Enum.map(Events.checkout(events, 3), & &1["kind"]) == ["kind_4", "kind_5"]

    # A new process reads them back
    again = c.start.(started: false)
    assert Events.count(again) == 2

    assert Events.ack(again, Enum.map(Events.checkout(again, 100), & &1["event_id"])) == false
    assert Store.get(store, :events) == nil
  end
end
