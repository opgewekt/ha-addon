defmodule OpgewektAgent.Platform.LinkTest do
  # Slipstream.SocketTest plays the platform in this test process; not async
  use Slipstream.SocketTest

  alias OpgewektAgent.{Options, Status, Store}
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

    start_link = fn ->
      start_supervised!(
        {Link,
         options: options,
         store: store,
         status: status,
         registration: FakeRegistration,
         serial_files: [],
         test_mode: true,
         name: nil},
        id: make_ref()
      )
    end

    %{store: store, status: status, start_link: start_link}
  end

  test "registers, connects with the token and joins", %{store: store, status: status} = c do
    client = c.start_link.()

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

    client = c.start_link.()
    accept_connect(client)
    assert_join("box:box-9", %{"hardware_id" => "pi-1"}, :ok)
    refute_received {:registered, _, _, _}
  end

  test "stores a config and acknowledges it", %{store: store} = c do
    client = c.start_link.()
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "config", %{"version" => 2, "payload" => %{"schema" => 1}})
    assert_push("box:box-1", "config_applied", %{"version" => 2})

    assert %{"version" => 2, "payload" => %{"schema" => 1}} = Store.get(store, :config)
  end

  test "a released box forgets everything and registers again",
       %{store: store, status: status} = c do
    client = c.start_link.()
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
    client = c.start_link.()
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
end
