defmodule OpgewektAgent.Platform.LinkTest do
  # Slipstream.SocketTest plays the platform in this test process; not async
  use Slipstream.SocketTest

  alias OpgewektAgent.{Events, Options, Status, Store, Telemetry}
  alias OpgewektAgent.Platform.Link

  @moduletag :tmp_dir

  # Stands in for OpgewektAgent.Platform.Registration
  defmodule FakeRegistration do
    def register(url, secret, hardware_id) do
      send(:persistent_term.get(__MODULE__), {:registered, url, secret, hardware_id})

      {:ok,
       %{
         "box_id" => "box-1",
         "token" => "token-#{System.unique_integer([:positive])}",
         "claim_code" => "ABCD-EFGH",
         "claim_code_expires_at" => "2099-01-01T00:00:00Z"
       }}
    end
  end

  setup %{tmp_dir: dir} do
    :persistent_term.put(FakeRegistration, self())
    store = start_supervised!({Store, data_dir: dir, name: nil})
    status = start_supervised!({Status, name: nil})
    {:ok, options} = Options.parse(%{"provisioning_secret" => "opw_secret"})

    start_link = fn extra ->
      start_supervised!(
        {Link,
         extra ++
           [
             options: options,
             store: store,
             status: status,
             registration: FakeRegistration,
             serial_files: [],
             test_mode: true,
             telemetry: nil,
             events: nil,
             name: nil
           ]},
        id: make_ref()
      )
    end

    %{store: store, status: status, start_link: start_link, dir: dir}
  end

  test "registers, connects with the token and joins", %{store: store, status: status} = c do
    client = c.start_link.([])

    assert_receive {:registered, "https://app.opgewekt.ai", "opw_secret",
                    "box-" <> _ = hardware_id}

    accept_connect(client)
    assert_join("box:box-1", %{"protocol" => 1, "hardware_id" => ^hardware_id}, :ok)

    _ = :sys.get_state(client)
    assert %{"box_id" => "box-1", "token" => "token-" <> _} = Store.get(store, :credentials)
    assert %{claim: %{"code" => "ABCD-EFGH"}} = Status.get(status)
  end

  test "a box with a token connects without registering again", %{store: store} = c do
    :ok =
      Store.put(store, :credentials, %{
        "box_id" => "box-9",
        "token" => "t",
        "hardware_id" => "pi-1"
      })

    client = c.start_link.([])
    accept_connect(client)
    assert_join("box:box-9", %{"hardware_id" => "pi-1"}, :ok)
    refute_received {:registered, _, _, _}
  end

  test "stores a config and acknowledges it", %{store: store} = c do
    client = c.start_link.([])
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "config", %{"version" => 2, "payload" => %{"schema" => 1}})
    assert_push("box:box-1", "config_applied", %{"version" => 2})

    assert %{"version" => 2, "payload" => %{"schema" => 1}} = Store.get(store, :config)
  end

  test "a released box forgets everything and registers again",
       %{store: store, status: status} = c do
    client = c.start_link.([])
    assert_receive {:registered, _, _, hardware_id}
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})
    push(client, "box:box-1", "config", %{"version" => 2, "payload" => %{}})
    assert_push("box:box-1", "config_applied", _)

    push(client, "box:box-1", "released", %{})

    # Same hardware id, so the platform recognises the box
    assert_receive {:registered, _, _, ^hardware_id}, 2_000
    _ = :sys.get_state(client)
    assert Store.get(store, :config) == nil
    assert %{"token" => _} = Store.get(store, :credentials)
    assert %{site_id: nil, claim: %{"code" => "ABCD-EFGH"}} = Status.get(status)
  end

  test "a token the platform refuses on connect leads to a new registration", c do
    client = c.start_link.([])
    assert_receive {:registered, _, _, _}

    # What Slipstream reports when the server answers the upgrade with 403
    send(
      client,
      {:__slipstream_event__,
       %Slipstream.Events.ChannelConnectFailed{
         reason: {:upgrade_failure, %{status_code: 403, resp_headers: [], reason: :forbidden}}
       }}
    )

    assert_receive {:registered, _, _, _}, 2_000
  end

  test "sends live readings while the platform asks for them", %{store: store} = c do
    :ok =
      Store.put(store, :config, %{
        "version" => 1,
        "payload" => %{
          "assets" => [
            %{
              "id" => "p1",
              "kind" => "grid_meter",
              "entities" => %{"power" => %{"entity_id" => "sensor.p", "direction" => "read"}}
            }
          ]
        }
      })

    client =
      c.start_link.(state_fun: fn _ -> %{"state" => "-250"} end, available_fun: fn -> true end)

    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "live_request", %{"interval_s" => 1, "seconds" => 2})

    reading = %{
      "asset_id" => "p1",
      "kind" => "grid_meter",
      "metric" => "power",
      "value" => -250.0
    }

    assert_push("box:box-1", "live", %{"readings" => [^reading]})
    assert_push("box:box-1", "live", %{"readings" => [^reading]}, _ref, 1_500)

    # Two seconds, one per second: then it stops
    refute_push("box:box-1", "live", _, 1_500)
  end

  describe "telemetry and events" do
    setup %{store: store, dir: dir} do
      :ok =
        Store.put(store, :config, %{
          "version" => 1,
          "payload" => %{
            "assets" => [
              %{
                "id" => "p1",
                "entities" => %{"power" => %{"entity_id" => "sensor.p", "direction" => "read"}}
              }
            ]
          }
        })

      events = start_supervised!({Events, store: store, name: nil, notify: nil})

      telemetry =
        start_supervised!(
          {Telemetry,
           data_dir: dir,
           store: store,
           events: nil,
           status: nil,
           notify: nil,
           auto: false,
           name: nil,
           state_fun: fn _ -> %{"state" => "42"} end,
           available_fun: fn -> true end}
        )

      # Two minutes of samples
      for s <- 10..120//10,
          do:
            Telemetry.tick(
              telemetry,
              DateTime.from_unix!(1_795_000_000 + s - rem(1_795_000_000, 60))
            )

      %{telemetry: telemetry, events: events}
    end

    test "sends buffered samples and events once linked; resends a batch without a reply", c do
      client = c.start_link.(telemetry: c.telemetry, events: c.events, reply_timeout_ms: 100)
      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

      # Telemetry first; each push waits for this process to take it
      assert_push("box:box-1", "telemetry", %{"batch_id" => id, "samples" => samples}, _ref)
      assert length(samples) == 12

      assert_push(
        "box:box-1",
        "events",
        %{"events" => [%{"kind" => "agent_started"}]},
        events_ref
      )

      reply(client, events_ref, {:ok, %{"stored" => 1, "duplicates" => 0, "rejected" => []}})

      # No reply: the same batch again
      assert_push("box:box-1", "telemetry", %{"batch_id" => ^id}, ref, 1_000)
      reply(client, ref, {:ok, %{"inserted" => 12, "rejected" => [], "duplicate" => false}})

      _ = :sys.get_state(client)
      assert Telemetry.count(c.telemetry) == 0
      assert Events.count(c.events) == 0
    end

    test "a rate-limited batch is sent again later with the same id", c do
      client = c.start_link.(telemetry: c.telemetry, events: nil)
      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

      assert_push("box:box-1", "telemetry", %{"batch_id" => id}, ref)
      reply(client, ref, {:error, %{"reason" => "rate_limited", "retry_after_s" => 1}})
      refute_push("box:box-1", "telemetry", _, 500)
      assert_push("box:box-1", "telemetry", %{"batch_id" => ^id}, ref, 1_500)
      reply(client, ref, {:ok, %{"inserted" => 12, "rejected" => [], "duplicate" => false}})

      _ = :sys.get_state(client)
      assert Telemetry.count(c.telemetry) == 0
    end

    test "an unlinked box keeps everything", c do
      client = c.start_link.(telemetry: c.telemetry, events: c.events)
      accept_connect(client)
      assert_join("box:box-1", _, :ok)
      refute_push("box:box-1", "telemetry", _, 200)
      assert Telemetry.count(c.telemetry) == 12
    end

    test "a released box forgets its samples and events", c do
      client = c.start_link.(telemetry: c.telemetry, events: c.events)
      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})
      assert_push("box:box-1", "telemetry", _)
      assert_push("box:box-1", "events", _)

      assert_received {:registered, _, _, _}
      push(client, "box:box-1", "released", %{})
      assert_receive {:registered, _, _, _}, 2_000
      assert Telemetry.count(c.telemetry) == 0
      assert Events.count(c.events) == 0
    end
  end
end
