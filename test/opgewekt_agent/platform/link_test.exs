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
         "name" => "opg-7k3m9x",
         "token" => "token-#{System.unique_integer([:positive])}",
         "claim_code" => "ABCD-EFGH",
         "claim_code_expires_at" => "2099-01-01T00:00:00Z"
       }}
    end
  end

  # Stands in for OpgewektAgent.Control: answers ev_live with its state
  defmodule FakeControl do
    use GenServer

    def start_link(ev), do: GenServer.start_link(__MODULE__, ev)

    @impl true
    def init(ev), do: {:ok, ev}

    @impl true
    def handle_call(:ev_live, _from, ev), do: {:reply, ev, ev}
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
    assert %{claim: %{"code" => "ABCD-EFGH"}, name: "opg-7k3m9x"} = Status.get(status)
    assert Store.get(store, :name) == "opg-7k3m9x"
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

  test "a box registered before names learns its name on join",
       %{store: store, status: status} = c do
    :ok =
      Store.put(store, :credentials, %{
        "box_id" => "box-9",
        "token" => "t",
        "hardware_id" => "pi-1"
      })

    client = c.start_link.([])
    accept_connect(client)
    assert_join("box:box-9", _, {:ok, %{"site_id" => nil, "name" => "opg-abc123"}})
    # Unclaimed without a claim code: it asks for one first
    assert_push("box:box-9", "claim_code_renew", _)

    _ = :sys.get_state(client)
    assert Store.get(store, :name) == "opg-abc123"
    assert %{name: "opg-abc123"} = Status.get(status)
  end

  test "stores a config and acknowledges it", %{store: store} = c do
    client = c.start_link.([])
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "config", %{"version" => 2, "payload" => %{"schema" => 1}})
    assert_push("box:box-1", "config_applied", %{"version" => 2})

    assert %{"version" => 2, "payload" => %{"schema" => 1}} = Store.get(store, :config)
  end

  test "a linked box sends Home Assistant's updates on join and when they change", c do
    report = %{hash: "h1", updates: [%{"entity_id" => "update.home_assistant_core_update"}]}
    :persistent_term.put({__MODULE__, :updates}, report)
    client = c.start_link.(updates_fun: fn -> :persistent_term.get({__MODULE__, :updates}) end)
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    assert_push("box:box-1", "updates", %{"hash" => "h1", "updates" => [_]})

    :persistent_term.put({__MODULE__, :updates}, %{report | hash: "h2"})
    send(client, {:home_assistant, :updates_changed})
    assert_push("box:box-1", "updates", %{"hash" => "h2"})
  end

  test "a linked box sends Home Assistant's solar forecast on join and when it changes", c do
    report = %{
      hash: "s1",
      forecasts: [%{"entry_id" => "e1", "domain" => "forecast_solar", "wh_hours" => %{}}]
    }

    :persistent_term.put({__MODULE__, :solar}, report)

    client =
      c.start_link.(solar_forecast_fun: fn -> :persistent_term.get({__MODULE__, :solar}) end)

    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    assert_push("box:box-1", "solar_forecast", %{"hash" => "s1", "forecasts" => [_]})

    :persistent_term.put({__MODULE__, :solar}, %{report | hash: "s2"})
    send(client, {:solar_forecast, :changed})
    assert_push("box:box-1", "solar_forecast", %{"hash" => "s2"})
  end

  test "makes a backup when asked and reports a failure", c do
    test_pid = self()

    backup_fun = fn run, opts ->
      send(test_pid, {:backup, run["backup_id"], opts[:token], opts[:platform_url]})
      if run["backup_id"] == "b1", do: :ok, else: {:error, "supervisor: no space"}
    end

    client = c.start_link.(backup_fun: backup_fun)
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "backup_run", %{"backup_id" => "b1", "password" => "P"})
    assert_push("box:box-1", "backup_started", %{"backup_id" => "b1"})
    assert_receive {:backup, "b1", "token-" <> _, "https://app.opgewekt.ai"}

    push(client, "box:box-1", "backup_run", %{"backup_id" => "b2", "password" => "P"})
    assert_push("box:box-1", "backup_started", %{"backup_id" => "b2"})

    assert_push("box:box-1", "backup_failed", %{
      "backup_id" => "b2",
      "reason" => "supervisor: no space"
    })
  end

  test "checks separately and verifies explicit Marketplace consent for the linked site", c do
    parent = self()

    command = fn %{"type" => type} ->
      send(parent, {:command, type})

      case type do
        "marketplace/info" ->
          {:ok, %{"warning_accepted" => Process.get(:accepted, false)}}

        "marketplace/warning/accept" ->
          Process.put(:accepted, true)
          {:ok, nil}
      end
    end

    client = c.start_link.(marketplace_command: command)
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})
    request = %{"site_id" => "site-1", "request_id" => "a", "action" => "check"}
    push(client, "box:box-1", "marketplace_warning", request)
    assert_receive {:command, "marketplace/info"}

    assert_push("box:box-1", "marketplace_warning_result", %{
      "request_id" => "a",
      "status" => "required"
    })

    refute_received {:command, _}

    push(client, "box:box-1", "marketplace_warning", %{
      request
      | "action" => "accept",
        "request_id" => "b"
    })

    assert_receive {:command, "marketplace/warning/accept"}
    assert_receive {:command, "marketplace/info"}

    assert_push("box:box-1", "marketplace_warning_result", %{
      "request_id" => "b",
      "status" => "accepted"
    })
  end

  test "installs an update when asked and reports how it went", c do
    test_pid = self()

    install_fun = fn install ->
      send(test_pid, {:install, install["entity_id"]})

      case install["install_id"] do
        "i1" -> :installed
        "i2" -> {:error, "No space left"}
        "i3" -> :unknown
      end
    end

    client = c.start_link.(install_fun: install_fun)
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "update_install", %{"install_id" => "i1", "entity_id" => "update.a"})

    assert_receive {:install, "update.a"}

    assert_push("box:box-1", "update_install_result", %{
      "install_id" => "i1",
      "status" => "installed"
    })

    push(client, "box:box-1", "update_install", %{"install_id" => "i2", "entity_id" => "update.b"})

    assert_push("box:box-1", "update_install_result", %{
      "install_id" => "i2",
      "status" => "failed",
      "reason" => "No space left"
    })

    push(client, "box:box-1", "update_install", %{"install_id" => "i3", "entity_id" => "update.c"})

    assert_receive {:install, "update.c"}
    refute_push("box:box-1", "update_install_result", %{"install_id" => "i3"})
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

  test "sends the charger's state with the live readings", %{store: store} = c do
    ev = %{"asset_id" => "ev", "charging" => true, "schedule" => "none"}
    control = start_supervised!({FakeControl, [ev]})

    client =
      c.start_link.(
        state_fun: fn _ -> nil end,
        available_fun: fn -> true end,
        control_server: control
      )

    :ok = Store.put(store, :config, %{"version" => 1, "payload" => %{"assets" => []}})
    accept_connect(client)
    assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

    push(client, "box:box-1", "live_request", %{"interval_s" => 1, "seconds" => 1})
    assert_push("box:box-1", "live", %{"readings" => [], "ev" => [^ev]})
  end

  describe "battery modes" do
    setup %{store: store, status: status} do
      task_sup = start_supervised!(Task.Supervisor)
      {:ok, options} = Options.parse(%{"provisioning_secret" => "opw_secret", "control" => "on"})
      test_pid = self()

      # The battery follows every mode at once; the test hears every script
      {:ok, battery} = Agent.start_link(fn -> "normal" end)

      activate = fn "script.opgewekt_battery_" <> mode = entity ->
        send(test_pid, {:activated, entity})
        Agent.update(battery, fn _ -> mode end)
      end

      powers = %{"normal" => "800", "charge" => "0", "hold_discharge" => "0"}

      state_fun = fn
        "sensor.charge" ->
          %{"state" => if(Agent.get(battery, & &1) == "charge", do: "2500", else: "0")}

        "sensor.discharge" ->
          %{"state" => powers[Agent.get(battery, & &1)]}

        "sensor.soc" ->
          %{"state" => "60"}
      end

      start = fn extra ->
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
               name: nil,
               task_supervisor: task_sup,
               activate: activate,
               state_fun: state_fun,
               available_fun: fn -> true end,
               mode_test: [step_ms: 60, settle_ms: 20, sample_ms: 10, keepalive_ms: 30]
             ]},
          id: make_ref()
        )
      end

      run = %{
        "test_id" => "t1",
        "test_type" => "battery_modes",
        "asset" => %{
          "kind" => "battery",
          "entities" => %{
            "power_charge" => %{"entity_id" => "sensor.charge", "direction" => "read"},
            "power_discharge" => %{"entity_id" => "sensor.discharge", "direction" => "read"},
            "soc" => %{"entity_id" => "sensor.soc", "direction" => "read"},
            "mode_normal" => %{
              "entity_id" => "script.opgewekt_battery_normal",
              "direction" => "write"
            },
            "mode_charge" => %{
              "entity_id" => "script.opgewekt_battery_charge",
              "direction" => "write"
            },
            "mode_hold_discharge" => %{
              "entity_id" => "script.opgewekt_battery_hold_discharge",
              "direction" => "write"
            }
          }
        }
      }

      %{start: start, run: run}
    end

    test "runs the test with control on and reports it", %{start: start, run: run, store: store} do
      client = start.([])
      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

      push(client, "box:box-1", "commissioning_run", run)
      assert_push("box:box-1", "commissioning_started", %{"test_id" => "t1"})

      assert_push(
        "box:box-1",
        "commissioning_result",
        %{
          "test_id" => "t1",
          "status" => "passed",
          "result" => %{"charge" => "ok", "hold_discharge" => "ok"}
        },
        _ref,
        2_000
      )

      assert_received {:activated, "script.opgewekt_battery_charge"}
      _ = :sys.get_state(client)
      assert Store.get(store, :test_restore) == nil
    end

    test "a cancelled test puts the battery back in normal", %{
      start: start,
      run: run,
      store: store
    } do
      client =
        start.(
          mode_test: [
            step_ms: 60_000,
            settle_ms: 20,
            sample_ms: 10,
            keepalive_ms: 30_000,
            sleep: &Process.sleep/1
          ]
        )

      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

      push(client, "box:box-1", "commissioning_run", run)
      assert_push("box:box-1", "commissioning_started", _)
      assert_receive {:activated, "script.opgewekt_battery_normal"}
      assert %{"entity_id" => "script.opgewekt_battery_normal"} = Store.get(store, :test_restore)

      # A distinct ID (even for another kind of actuator) cannot occupy
      # the one recovery slot. A reconnect must not interrupt the writer.
      send(client, {:home_assistant, :ha_ready})

      for type <- ["battery_modes", "ev_current_limit"] do
        push(client, "box:box-1", "commissioning_run", %{
          run
          | "test_id" => type,
            "test_type" => type
        })

        assert_push("box:box-1", "commissioning_started", %{"test_id" => ^type})

        assert_push("box:box-1", "commissioning_result", %{
          "test_id" => ^type,
          "status" => "failed",
          "result" => %{"reason" => "commissioning_busy"}
        })
      end

      assert %{"test_id" => "t1"} = Store.get(store, :test_restore)
      refute_received {:activated, _}

      push(client, "box:box-1", "commissioning_cancelled", %{"test_id" => "t1"})
      _ = :sys.get_state(client)
      assert_receive {:activated, "script.opgewekt_battery_normal"}
      assert Store.get(store, :test_restore) == nil
    end

    test "unconfirmed SBSE stop blocks control and new writes until both reports advance twice",
         %{start: start, store: store, run: run} do
      client_pid = self()

      control =
        start_supervised!(
          {OpgewektAgent.Control, name: nil, store: store, status: nil, auto: false}
        )

      reports = start_supervised!({Agent, fn -> ~U[2025-01-01 00:00:00Z] end}, id: :reports)
      frozen = ~U[2026-01-01 00:00:00Z]
      clock = fn -> DateTime.add(frozen, Process.get(:elapsed, 0), :millisecond) end

      client =
        start.(
          control_server: control,
          activate: fn id ->
            send(client_pid, {:stop, id})
            :ok
          end,
          battery_reports: fn _ ->
            ts = DateTime.to_iso8601(Agent.get(reports, & &1))

            Map.new(
              ~w(sensor.charge sensor.discharge),
              &{&1, %{"state" => "0", "last_reported" => ts}}
            )
          end,
          mode_test: [
            battery_reports: fn _ ->
              ts = DateTime.to_iso8601(frozen)

              Map.new(
                ~w(sensor.charge sensor.discharge),
                &{&1, %{"state" => "0", "last_reported" => ts, "last_updated" => ts}}
              )
            end,
            state_fun: fn id ->
              value = Map.get(%{"sensor.p1" => "1000", "sensor.soc" => "50"}, id, "0")
              at = if id in ~w(sensor.charge sensor.discharge), do: frozen, else: clock.()
              %{"state" => value, "last_updated" => DateTime.to_iso8601(at)}
            end,
            activate_with: fn _, %{"setpoint_w" => 0} -> :ok end,
            clock: fn -> Process.get(:elapsed, 0) end,
            utc_now: clock,
            sleep: fn ms -> Process.put(:elapsed, Process.get(:elapsed, 0) + ms) end
          ]
        )

      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})

      modes =
        for m <- ~w(normal hold_discharge charge hold_charge discharge), into: %{} do
          {"mode_" <> m, %{"entity_id" => "script.opgewekt_sbse_" <> m}}
        end

      asset =
        Map.merge(run["asset"], %{
          "id" => "bat",
          "adapter" => "sma_sbse",
          "specs" => %{"max_charge_w" => 500, "max_discharge_w" => 500},
          "entities" => Map.merge(run["asset"]["entities"], modes)
        })

      safety = %{
        "max_grid_import_w" => 4000,
        "min_soc_pct" => 10,
        "grid_power" => %{"direction" => "read", "entity_id" => "sensor.p1"}
      }

      push(
        client,
        "box:box-1",
        "commissioning_run",
        Map.merge(run, %{"asset" => asset, "sbse_safety" => safety})
      )

      assert_push("box:box-1", "commissioning_started", _)

      assert_push("box:box-1", "commissioning_result", %{
        "status" => "failed",
        "result" => %{"reason" => "idle_unconfirmed"}
      })

      assert_receive {:stop, "script.opgewekt_sbse_normal"}
      assert "bat" in :sys.get_state(control).paused
      push(client, "box:box-1", "commissioning_run", %{run | "test_id" => "blocked"})
      assert_push("box:box-1", "commissioning_started", %{"test_id" => "blocked"})

      assert_push("box:box-1", "commissioning_result", %{
        "test_id" => "blocked",
        "result" => %{"reason" => "commissioning_busy"}
      })

      poll = fn ->
        {token, _} = :sys.get_state(client).assigns.idle_check
        send(client, {:verify_idle, token})
        _ = :sys.get_state(client)
      end

      Agent.update(reports, fn _ -> DateTime.utc_now() end)
      poll.()
      poll.()
      assert %{"asset_id" => "bat"} = Store.get(store, :test_restore)
      assert "bat" in :sys.get_state(control).paused
      Agent.update(reports, fn _ -> DateTime.utc_now() end)
      poll.()
      assert Store.get(store, :test_restore) == nil
      refute "bat" in :sys.get_state(control).paused
    end

    test "a restarted link restores SBSE to zero without replaying the interrupted test",
         %{start: start, store: store, run: run} do
      test_pid = self()

      restore = %{
        "test_type" => "battery_modes",
        "test_id" => "t1",
        "asset_id" => "bat",
        "entity_id" => "script.opgewekt_sbse_normal",
        "sbse" => Map.take(run["asset"]["entities"], ~w(power_charge power_discharge))
      }

      :ok = Store.put(store, :test_restore, restore)

      client =
        start.(
          activate: fn id ->
            send(test_pid, {:restore, id})
            :ok
          end
        )

      assert_receive {:restore, "script.opgewekt_sbse_normal"}
      accept_connect(client)
      assert_join("box:box-1", _, {:ok, %{"site_id" => "site-1"}})
      push(client, "box:box-1", "commissioning_run", run)

      assert_push("box:box-1", "commissioning_result", %{
        "test_id" => "t1",
        "status" => "failed",
        "result" => %{"reason" => "interrupted"}
      })

      assert Store.get(store, :test_restore) == restore
      refute_received {:activated, _}
    end

    test "after a restart mid-test, the battery goes back to normal", %{
      start: start,
      store: store
    } do
      :ok = Store.put(store, :restore, %{"entity_id" => "script.opgewekt_battery_normal"})
      client = start.([])
      assert_receive {:activated, "script.opgewekt_battery_normal"}
      _ = :sys.get_state(client)
      assert Store.get(store, :restore) == nil
    end
  end

  test "after a restart mid-test, the car's current goes back and a car the test started stops",
       %{store: store} = c do
    test_pid = self()

    :ok =
      Store.put(store, :restore, %{
        "entity_id" => "number.limit",
        "value" => 16,
        "switch_off" => "switch.charge"
      })

    client =
      c.start_link.(
        available_fun: fn -> true end,
        set_number: fn entity, value -> send(test_pid, {:set, entity, value}) && :ok end,
        switch: fn entity, on? -> send(test_pid, {:switch, entity, on?}) && :ok end
      )

    assert_receive {:set, "number.limit", 16}
    assert_receive {:switch, "switch.charge", false}
    _ = :sys.get_state(client)
    assert Store.get(store, :restore) == nil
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
