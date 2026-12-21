defmodule OpgewektAgent.Platform.Session do
  @moduledoc """
  The box protocol from the box's side, without a socket: what the box
  says when it joins and how it answers each message from the platform.
  Pure, so it can be tested on its own; `OpgewektAgent.Platform.Link`
  carries out the actions. See `docs/wiki/box-protocol.md` in the platform
  repository.

  Actions:

    * `{:push, event, payload}` - send a message to the platform
    * `{:store, key, value}` - persist a value (`OpgewektAgent.Store`)
    * `{:status, map}` - update the status page
    * `{:log, level, text}` - log a line
    * `:send_inventory` - send Home Assistant's inventory, if it has one
    * `:send_updates` - send Home Assistant's update entities, once settled
    * `:send_solar_forecast` - send Home Assistant's solar forecast, if it
      has one (`OpgewektAgent.SolarForecast`)
    * `{:later, ms, action}` - carry out `action` after `ms`
    * `:deliver` - send buffered telemetry and events (the box is linked)
    * `{:live, interval_ms, duration_ms}` - send live readings every
      `interval_ms` for the next `duration_ms`
    * `{:run_reading_test, run}` - run a read-only commissioning test
      (`OpgewektAgent.Commissioning`) and report it with `test_finished/2`
    * `{:run_mode_test, run}` - run `battery_modes`
      (`OpgewektAgent.Commissioning.BatteryModes`), only with `control` on
    * `{:cancel_test, test_id}` - stop a running test
    * `{:run_backup, run}` - make and upload a backup (`OpgewektAgent.Backup`)
    * `{:run_install, install}` - install an update through Home Assistant
      (`OpgewektAgent.UpdateInstall`) and report it with `install_finished/3`
    * `:reregister` - the box was released: forget the token, register again

  Until the control loop exists (M19) the box doesn't steer anything: it
  reports `edge_mode` `unknown`, acknowledges configs and plans once they
  are stored and runs the read-only commissioning tests. Tests that write
  fail with reason `control_off` unless the `control` option is `on`; then
  the box runs `battery_modes` and `ev_current_limit` and answers the types it can't run yet with
  `not_supported`.
  """

  defstruct [
    :box_id,
    :name,
    :hardware_id,
    :site_id,
    :claim,
    :config_version,
    :plan_version,
    ha_version: nil,
    control: "off",
    edge_mode: "unknown",
    running_tests: MapSet.new(),
    running_backup: nil,
    # Update entities being installed
    running_installs: MapSet.new(),
    finished_tests: %{}
  ]

  @type t :: %__MODULE__{}
  @type action ::
          {:push, String.t(), map()}
          | {:store, atom(), term()}
          | {:status, map()}
          | {:log, :info | :warning | :error, String.t()}
          | :send_inventory
          | :send_updates
          | :send_solar_forecast
          | {:later, pos_integer(), action()}
          | :deliver
          | {:live, pos_integer(), pos_integer()}
          | {:run_reading_test, map()}
          | {:run_mode_test, map()}
          | {:cancel_test, String.t()}
          | {:run_backup, map()}
          | {:marketplace, String.t(), String.t()}
          | {:run_install, map()}
          | :reregister

  @protocol 1

  # Tests that write, and that this box can run
  @writing_tests ~w(battery_modes ev_current_limit)

  # Renew the claim code when it expires within this many seconds
  @claim_renew_margin 3_600

  @doc """
  A session from the stored state: credentials, claim code, config and plan.
  """
  def new(%{"box_id" => box_id, "hardware_id" => hardware_id}, stored \\ %{}) do
    %__MODULE__{
      box_id: box_id,
      name: stored[:name],
      hardware_id: hardware_id,
      claim: stored[:claim],
      config_version: get_in(stored, [:config, "version"]),
      plan_version: get_in(stored, [:plan, "version"]),
      finished_tests: stored[:tests] || %{},
      control: stored[:control] || "off"
    }
  end

  @doc "The topic the box joins."
  def topic(%__MODULE__{box_id: box_id}), do: "box:" <> box_id

  @doc "The join payload: who the box is and what it runs."
  def join_params(%__MODULE__{} = session) do
    session
    |> heartbeat()
    |> Map.merge(%{"protocol" => @protocol, "hardware_id" => session.hardware_id})
  end

  @doc "The heartbeat payload."
  def heartbeat(%__MODULE__{} = session) do
    %{
      "agent_version" => OpgewektAgent.version(),
      "ha_version" => session.ha_version,
      "edge_mode" => session.edge_mode,
      "applied_config_version" => session.config_version,
      "applied_plan_version" => session.plan_version
    }
  end

  @doc """
  Handles the join reply. A claimed box sends its inventory, updates and
  solar forecast; an unclaimed
  box renews its claim code when it has none or it expires soon.
  """
  @spec joined(t(), map(), DateTime.t()) :: {t(), [action()]}
  def joined(%__MODULE__{} = session, reply, now \\ DateTime.utc_now()) do
    name = reply["name"] || session.name
    store_name = if name != session.name, do: [{:store, :name, name}], else: []
    session = %{session | site_id: reply["site_id"], name: name}

    {session,
     store_name ++
       [
         {:status, %{connection: :connected, site_id: session.site_id, name: name}},
         {:log, :info, "Connected to the platform" <> linked(session)}
       ] ++
       renew_claim(session, now) ++
       if(session.site_id,
         do: [:send_inventory, :send_updates, :send_solar_forecast, :deliver],
         else: []
       )}
  end

  defp linked(%__MODULE__{site_id: nil}), do: ", not linked to an installation yet"
  defp linked(%__MODULE__{site_id: site_id}), do: ", linked to installation #{site_id}"

  @doc """
  Pushes `claim_code_renew` when the box is unclaimed and its claim code is
  missing or about to expire. Called on join and with every heartbeat.
  """
  @spec renew_claim(t(), DateTime.t()) :: [action()]
  def renew_claim(%__MODULE__{site_id: site_id}, _now) when is_binary(site_id), do: []

  def renew_claim(%__MODULE__{claim: claim}, now) do
    expires_soon? =
      with %{"expires_at" => expires_at} <- claim,
           {:ok, expires_at, _} <- DateTime.from_iso8601(expires_at) do
        DateTime.diff(expires_at, now) < @claim_renew_margin
      else
        _ -> true
      end

    if expires_soon?, do: [{:push, "claim_code_renew", %{}}], else: []
  end

  @doc "Handles the reply to one of the box's own pushes."
  @spec reply(t(), String.t(), {:ok | :error, map()}) :: {t(), [action()]}
  def reply(session, "claim_code_renew", {:ok, %{"claim_code" => code, "expires_at" => at}}) do
    claim = %{"code" => code, "expires_at" => at}

    {%{session | claim: claim},
     [{:store, :claim, claim}, {:status, %{claim: claim}}, {:log, :info, "New claim code"}]}
  end

  # The platform takes one a minute: send the current one again later
  def reply(session, "solar_forecast", {:ok, %{"ignored" => true}}),
    do: {session, [{:later, 65_000, :send_solar_forecast}]}

  def reply(session, event, {:error, %{"reason" => reason} = error}) do
    {session,
     [
       {:log, :warning,
        "The platform refused #{event}: #{reason} #{inspect(Map.delete(error, "reason"))}"}
     ]}
  end

  def reply(session, _event, _reply), do: {session, []}

  @doc "Handles a message from the platform."
  @spec handle(t(), String.t(), map()) :: {t(), [action()]}
  def handle(session, "claimed", %{"site_id" => site_id}) do
    {%{session | site_id: site_id, claim: nil},
     [
       {:store, :claim, nil},
       {:status, %{site_id: site_id, claim: nil}},
       {:log, :info, "Linked to installation #{site_id}"},
       :send_inventory,
       :send_updates,
       :send_solar_forecast,
       :deliver
     ]}
  end

  def handle(session, "config", %{"version" => version, "payload" => payload})
      when is_integer(version) and is_map(payload) do
    {%{session | config_version: version},
     [
       {:store, :config, %{"version" => version, "payload" => payload}},
       {:status, %{config_version: version}},
       {:log, :info, "Stored config v#{version}"},
       {:push, "config_applied", %{"version" => version}}
     ]}
  end

  def handle(session, "plan", %{"version" => version} = plan) when is_integer(version) do
    {%{session | plan_version: version},
     [
       {:store, :plan, plan},
       {:status, %{plan_version: version, plan_expires_at: plan["expires_at"]}},
       {:log, :info, "Stored plan v#{version} (until #{plan["expires_at"]})"},
       {:push, "plan_applied", %{"version" => version}}
     ]}
  end

  def handle(session, "plan_revoked", %{"version" => version} = payload) do
    {%{session | plan_version: nil},
     [
       {:store, :plan, nil},
       {:status, %{plan_version: nil, plan_expires_at: nil}},
       {:log, :info, "Plan v#{version} revoked (#{payload["reason"]})"}
     ]}
  end

  def handle(session, "commissioning_run", %{"test_id" => test_id} = run) do
    cond do
      # Sent again after a reconnect: report the outcome again
      result = session.finished_tests[test_id] ->
        {session, [{:push, "commissioning_result", result}]}

      test_id in session.running_tests ->
        {session, []}

      OpgewektAgent.Commissioning.read_only?(run["test_type"]) ->
        {%{session | running_tests: MapSet.put(session.running_tests, test_id)},
         [
           {:log, :info, "Running commissioning test #{run["test_type"]}"},
           {:push, "commissioning_started", %{"test_id" => test_id}},
           {:run_reading_test, run}
         ]}

      session.control != "on" ->
        refuse(session, run, %{"reason" => "control_off", "control" => session.control})

      run["test_type"] in @writing_tests ->
        {%{session | running_tests: MapSet.put(session.running_tests, test_id)},
         [
           {:log, :info, "Running commissioning test #{run["test_type"]}"},
           {:push, "commissioning_started", %{"test_id" => test_id}},
           {:run_mode_test, run}
         ]}

      true ->
        refuse(session, run, %{"reason" => "not_supported"})
    end
  end

  def handle(session, "commissioning_cancelled", %{"test_id" => test_id}) do
    {%{session | running_tests: MapSet.delete(session.running_tests, test_id)},
     [{:cancel_test, test_id}, {:log, :info, "Commissioning test cancelled"}]}
  end

  # Someone watches the installation in the portal
  def handle(session, "live_request", payload) do
    interval_s = clamp(payload["interval_s"], 1, 10, 2)
    seconds = clamp(payload["seconds"], 1, 300, 60)
    {session, [{:live, interval_s * 1_000, seconds * 1_000}]}
  end

  # Sent again after every join while the platform waits for it: a backup
  # that is being made carries on. One at a time.
  def handle(session, "backup_run", %{"backup_id" => id, "password" => password} = run)
      when is_binary(id) and is_binary(password) do
    cond do
      session.running_backup == id ->
        {session, []}

      session.running_backup != nil ->
        {session, [{:push, "backup_failed", %{"backup_id" => id, "reason" => "busy"}}]}

      true ->
        {%{session | running_backup: id},
         [
           {:log, :info, "Making a backup for the platform"},
           {:push, "backup_started", %{"backup_id" => id}},
           {:run_backup, run}
         ]}
    end
  end

  # Sent again after every join while the platform hasn't seen it start.
  # One install per entity at a time.
  def handle(session, "update_install", %{"install_id" => id, "entity_id" => entity_id} = install)
      when is_binary(id) and is_binary(entity_id) do
    if MapSet.member?(session.running_installs, entity_id) do
      {session, []}
    else
      {%{session | running_installs: MapSet.put(session.running_installs, entity_id)},
       [
         {:log, :info, "Installing #{entity_id} #{install["version"]} for the platform"},
         {:run_install, install}
       ]}
    end
  end

  def handle(%{site_id: site} = session, "marketplace_warning", %{
        "site_id" => site,
        "request_id" => id,
        "action" => action
      })
      when is_binary(site) and is_binary(id) and action in ["check", "accept"] do
    {session, [{:marketplace, id, action}]}
  end

  def handle(session, "inventory_request", _payload),
    do: {session, [{:log, :info, "Inventory requested"}, :send_inventory, :send_updates]}

  def handle(session, "released", _payload),
    do: {session, [{:log, :warning, "Released by the platform; registering again"}, :reregister]}

  def handle(session, event, _payload),
    do: {session, [{:log, :warning, "Ignoring unknown message #{event}"}]}

  @doc "A backup ended: reports a failure to the platform."
  @spec backup_finished(t(), String.t(), :ok | {:error, String.t()}) :: {t(), [action()]}
  def backup_finished(session, id, result) do
    session = if session.running_backup == id, do: %{session | running_backup: nil}, else: session

    case result do
      :ok ->
        {session, [{:log, :info, "Backup uploaded"}]}

      {:error, reason} ->
        {session,
         [
           {:log, :warning, "Backup failed: #{reason}"},
           {:push, "backup_failed",
            %{"backup_id" => id, "reason" => String.slice(reason, 0, 200)}}
         ]}
    end
  end

  @doc """
  An update install ended (`OpgewektAgent.UpdateInstall.run/2`): reports it
  to the platform, except when Home Assistant gave no answer.
  """
  @spec install_finished(t(), map(), OpgewektAgent.UpdateInstall.result()) :: {t(), [action()]}
  def install_finished(session, %{"install_id" => id, "entity_id" => entity_id}, result) do
    session = %{session | running_installs: MapSet.delete(session.running_installs, entity_id)}

    case result do
      :installed ->
        {session,
         [
           {:log, :info, "Installed #{entity_id}"},
           {:push, "update_install_result", %{"install_id" => id, "status" => "installed"}}
         ]}

      {:error, reason} ->
        {session,
         [
           {:log, :warning, "Installing #{entity_id} failed: #{reason}"},
           {:push, "update_install_result",
            %{"install_id" => id, "status" => "failed", "reason" => String.slice(reason, 0, 200)}}
         ]}

      :unknown ->
        {session, [{:log, :info, "Installing #{entity_id}: no answer, the update entity tells"}]}
    end
  end

  defp refuse(session, %{"test_id" => test_id} = run, result) do
    {session,
     [
       {:log, :warning, "Refusing commissioning test #{run["test_type"]}: #{result["reason"]}"},
       {:push, "commissioning_result",
        %{"test_id" => test_id, "status" => "failed", "result" => result}}
     ]}
  end

  defp clamp(value, min, max, _default) when is_integer(value), do: value |> max(min) |> min(max)
  defp clamp(_value, _min, _max, default), do: default

  @doc """
  A reading test finished: reports it, and remembers the outcome (the last
  20) so it can be reported again when the platform resends the test.
  """
  @spec test_finished(t(), map()) :: {t(), [action()]}
  def test_finished(session, %{"test_id" => test_id, "status" => status} = result) do
    finished =
      session.finished_tests
      |> Map.put(test_id, result)
      |> Enum.take(-20)
      |> Map.new()

    {%{
       session
       | running_tests: MapSet.delete(session.running_tests, test_id),
         finished_tests: finished
     },
     [
       {:store, :tests, finished},
       {:log, :info, "Commissioning test #{status}"},
       {:push, "commissioning_result", result}
     ]}
  end
end
