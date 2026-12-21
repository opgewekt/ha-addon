defmodule OpgewektAgent.Platform.SessionTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Platform.Session

  @now ~U[2026-11-27 12:00:00Z]

  setup do
    %{session: Session.new(%{"box_id" => "b1", "hardware_id" => "pi-abc123"})}
  end

  defp pushes(actions), do: for({:push, event, payload} <- actions, do: {event, payload})
  defp stores(actions), do: for({:store, key, value} <- actions, do: {key, value})

  test "joins with who it is and what it runs" do
    session =
      Session.new(%{"box_id" => "b1", "hardware_id" => "pi-abc123"}, %{
        config: %{"version" => 4, "payload" => %{}},
        plan: %{"version" => 12}
      })

    assert Session.topic(session) == "box:b1"

    assert %{
             "protocol" => 1,
             "hardware_id" => "pi-abc123",
             "edge_mode" => "unknown",
             "applied_config_version" => 4,
             "applied_plan_version" => 12,
             "agent_version" => _
           } = Session.join_params(session)
  end

  test "an unclaimed box renews a missing or expiring claim code", %{session: session} do
    {_session, actions} = Session.joined(session, %{"site_id" => nil}, @now)
    assert [{"claim_code_renew", %{}}] = pushes(actions)

    fresh = %{session | claim: %{"code" => "ABCD-EFGH", "expires_at" => "2026-11-29T12:00:00Z"}}
    {_session, actions} = Session.joined(fresh, %{"site_id" => nil}, @now)
    assert pushes(actions) == []

    expiring = %{
      session
      | claim: %{"code" => "ABCD-EFGH", "expires_at" => "2026-11-27T12:30:00Z"}
    }

    assert [{:push, "claim_code_renew", _}] = Session.renew_claim(expiring, @now)

    {claimed, _} = Session.joined(session, %{"site_id" => "s1"}, @now)
    assert Session.renew_claim(claimed, @now) == []
  end

  test "stores the name from the join reply when it is new", %{session: session} do
    {session, actions} =
      Session.joined(session, %{"site_id" => nil, "name" => "opg-7k3m9x"}, @now)

    assert session.name == "opg-7k3m9x"
    assert [{:name, "opg-7k3m9x"}] = stores(actions)

    {_session, actions} =
      Session.joined(session, %{"site_id" => nil, "name" => "opg-7k3m9x"}, @now)

    assert stores(actions) == []
  end

  test "stores a renewed claim code", %{session: session} do
    reply = {:ok, %{"claim_code" => "WXYZ-2345", "expires_at" => "2026-11-29T12:00:00Z"}}
    {session, actions} = Session.reply(session, "claim_code_renew", reply)

    assert session.claim["code"] == "WXYZ-2345"
    assert [{:claim, %{"code" => "WXYZ-2345"}}] = stores(actions)
  end

  test "being claimed forgets the claim code and sends the inventory and updates", %{
    session: session
  } do
    {session, actions} = Session.handle(session, "claimed", %{"site_id" => "s1"})
    assert session.site_id == "s1"
    assert [{:claim, nil}] = stores(actions)
    assert :send_inventory in actions
    assert :send_updates in actions
    assert :send_solar_forecast in actions
    assert :deliver in actions
  end

  test "a solar forecast the platform ignored (too soon) goes again later", %{session: session} do
    assert {_, [{:later, 65_000, :send_solar_forecast}]} =
             Session.reply(session, "solar_forecast", {:ok, %{"ignored" => true}})

    assert {_, []} = Session.reply(session, "solar_forecast", {:ok, %{"stored" => 96}})
  end

  test "a live request asks for readings at a bounded rate", %{session: session} do
    assert {_, [{:live, 2_000, 60_000}]} =
             Session.handle(session, "live_request", %{"interval_s" => 2, "seconds" => 60})

    assert {_, [{:live, 1_000, 300_000}]} =
             Session.handle(session, "live_request", %{"interval_s" => 0, "seconds" => 9_999})

    assert {_, [{:live, 2_000, 60_000}]} = Session.handle(session, "live_request", %{})
  end

  test "a claimed box sends its inventory and updates on join and on request", %{
    session: session
  } do
    {_session, actions} = Session.joined(session, %{"site_id" => "s1"}, @now)
    assert :send_inventory in actions
    assert :send_updates in actions
    assert :send_solar_forecast in actions
    assert :deliver in actions

    {_session, actions} = Session.joined(session, %{"site_id" => nil}, @now)
    refute :send_inventory in actions
    refute :send_updates in actions
    refute :send_solar_forecast in actions
    refute :deliver in actions

    {_session, actions} = Session.handle(session, "inventory_request", %{})
    assert :send_inventory in actions
    assert :send_updates in actions
  end

  test "stores configs and plans and acknowledges them", %{session: session} do
    {session, actions} =
      Session.handle(session, "config", %{"version" => 3, "payload" => %{"schema" => 1}})

    assert [{:config, %{"version" => 3, "payload" => %{"schema" => 1}}}] = stores(actions)
    assert [{"config_applied", %{"version" => 3}}] = pushes(actions)

    plan = %{"version" => 7, "expires_at" => "2026-11-28T12:00:00Z", "slots" => []}
    {session, actions} = Session.handle(session, "plan", plan)
    assert [{:plan, ^plan}] = stores(actions)
    assert [{"plan_applied", %{"version" => 7}}] = pushes(actions)

    assert %{"applied_config_version" => 3, "applied_plan_version" => 7} =
             Session.heartbeat(session)

    {session, actions} =
      Session.handle(session, "plan_revoked", %{"version" => 7, "reason" => "site_paused"})

    assert [{:plan, nil}] = stores(actions)
    assert %{"applied_plan_version" => nil} = Session.heartbeat(session)
  end

  test "refuses commissioning tests while control is off", %{session: session} do
    {_session, actions} =
      Session.handle(session, "commissioning_run", %{
        "test_id" => "t1",
        "test_type" => "export_limit"
      })

    assert [
             {"commissioning_result",
              %{"test_id" => "t1", "status" => "failed", "result" => %{"reason" => "control_off"}}}
           ] = pushes(actions)
  end

  test "with control on, runs battery_modes and refuses what it can't run yet", %{
    session: session
  } do
    session = %{session | control: "on"}
    run = %{"test_id" => "t3", "test_type" => "battery_modes", "asset" => %{}}
    {session, actions} = Session.handle(session, "commissioning_run", run)
    assert [{"commissioning_started", %{"test_id" => "t3"}}] = pushes(actions)
    assert {:run_mode_test, ^run} = List.keyfind(actions, :run_mode_test, 0)

    {_session, actions} =
      Session.handle(session, "commissioning_run", %{
        "test_id" => "t4",
        "test_type" => "export_limit"
      })

    assert [{"commissioning_result", %{"result" => %{"reason" => "not_supported"}}}] =
             pushes(actions)
  end

  test "runs reading tests even with control off, and reports them again", %{session: session} do
    run = %{"test_id" => "t2", "test_type" => "grid_meter_reading", "asset" => %{}}
    {session, actions} = Session.handle(session, "commissioning_run", run)

    assert [{"commissioning_started", %{"test_id" => "t2"}}] = pushes(actions)
    assert {:run_reading_test, ^run} = List.keyfind(actions, :run_reading_test, 0)

    # Sent again while running: nothing new
    assert {_, []} = Session.handle(session, "commissioning_run", run)

    result = %{"test_id" => "t2", "status" => "passed", "result" => %{"samples" => 6}}
    {session, actions} = Session.test_finished(session, result)
    assert [{"commissioning_result", ^result}] = pushes(actions)
    assert [{:tests, %{"t2" => ^result}}] = stores(actions)

    # Sent again after a reconnect: the stored outcome
    {_session, actions} = Session.handle(session, "commissioning_run", run)
    assert [{"commissioning_result", ^result}] = pushes(actions)
  end

  test "a release makes it register again", %{session: session} do
    assert {_session, actions} = Session.handle(session, "released", %{})
    assert :reregister in actions
  end

  test "unknown messages are ignored", %{session: session} do
    assert {^session, [{:log, :warning, _}]} = Session.handle(session, "launch_rockets", %{})
  end

  test "runs one backup at a time and reports failures", %{session: session} do
    run = %{"backup_id" => "b1", "password" => "P"}
    {session, actions} = Session.handle(session, "backup_run", run)
    assert [{"backup_started", %{"backup_id" => "b1"}}] = pushes(actions)
    assert {:run_backup, ^run} = List.last(actions)

    # Sent again after a reconnect: carries on
    assert {^session, []} = Session.handle(session, "backup_run", run)

    {_session, actions} = Session.handle(session, "backup_run", %{run | "backup_id" => "b2"})
    assert [{"backup_failed", %{"backup_id" => "b2", "reason" => "busy"}}] = pushes(actions)

    {session, actions} = Session.backup_finished(session, "b1", {:error, "supervisor: full"})

    assert [{"backup_failed", %{"backup_id" => "b1", "reason" => "supervisor: full"}}] =
             pushes(actions)

    assert session.running_backup == nil

    {_session, actions} = Session.backup_finished(session, "b1", :ok)
    assert pushes(actions) == []
  end

  test "ignores Marketplace acceptance addressed to another site or an unclaimed box", %{
    session: session
  } do
    request = %{"site_id" => "another", "request_id" => "r", "action" => "accept"}

    for site <- [nil, "linked"] do
      {_, actions} = Session.handle(%{session | site_id: site}, "marketplace_warning", request)
      refute Enum.any?(actions, &match?({:marketplace, _, _}, &1))
    end
  end

  test "Marketplace acceptance requires a successful status readback" do
    assert "unavailable" ==
             OpgewektAgent.Marketplace.run("accept", fn
               %{"type" => "marketplace/warning/accept"} -> {:ok, nil}
               %{"type" => "marketplace/info"} -> {:ok, %{"warning_accepted" => false}}
             end)

    assert "unavailable" ==
             OpgewektAgent.Marketplace.run("accept", fn _ -> {:error, :unauthorized} end)
  end

  test "installs one update per entity at a time and reports how it went", %{session: session} do
    install = %{"install_id" => "i1", "entity_id" => "update.core", "version" => "2026.12.0"}
    {session, actions} = Session.handle(session, "update_install", install)
    assert {:run_install, ^install} = List.last(actions)
    assert pushes(actions) == []

    # Sent again after a reconnect: carries on
    assert {^session, []} = Session.handle(session, "update_install", install)

    {session, actions} = Session.install_finished(session, install, :installed)

    assert [{"update_install_result", %{"install_id" => "i1", "status" => "installed"}}] =
             pushes(actions)

    assert MapSet.size(session.running_installs) == 0

    {_session, actions} =
      Session.install_finished(session, install, {:error, String.duplicate("x", 300)})

    assert [{"update_install_result", %{"status" => "failed", "reason" => reason}}] =
             pushes(actions)

    assert String.length(reason) == 200

    {_session, actions} = Session.install_finished(session, install, :unknown)
    assert pushes(actions) == []
  end
end
