defmodule OpgewektAgent.Platform.Link do
  @moduledoc """
  The connection to the platform: registers the box when it has no token
  yet, then keeps a Phoenix Channels connection (Slipstream) open, sends
  heartbeats and carries out what `OpgewektAgent.Platform.Session` decides.

  It also delivers what the box buffers: telemetry batches
  (`OpgewektAgent.Telemetry`) and events (`OpgewektAgent.Events`), one
  message per channel at a time. Without a reply within 30 s, or after a
  reconnect, the same batch is sent again; the platform stores it once.
  After a delivery it sends the next one 5 s later while more is waiting,
  so a long outage catches up in full batches.

  Registration failures are retried: a wrong secret or a box that must be
  released first every 15 minutes, an unreachable platform with growing
  delays. A dropped connection is reconnected with backoff (1 s up to a
  minute). A token the platform no longer accepts (released while offline)
  makes the box forget it and register again.

  Without a provisioning secret it waits: Home Assistant restarts the
  add-on when the installer changes the options.
  """
  use Slipstream

  require Logger

  alias OpgewektAgent.{Identity, Status, Store}
  alias OpgewektAgent.Commissioning.SunnyBoyIdle
  alias OpgewektAgent.Platform.{Outbox, Registration, Session}

  @reconnect_after_msec [1_000, 2_000, 5_000, 10_000, 30_000, 60_000]
  @retry_registration_ms 15 * 60 * 1_000
  @retry_unavailable_ms [30_000, 60_000, 120_000, 300_000]
  @retry_join_ms 10 * 60 * 1_000
  @reply_timeout_ms 30_000
  @next_after_ms %{"telemetry" => 5_000, "events" => 1_000}

  @doc """
  Options: `:options` (`OpgewektAgent.Options`), and for tests `:store`,
  `:status`, `:registration` (a module with `register/3`), `:serial_files`,
  `:telemetry` and `:events` (their servers, nil for none), `:reply_timeout_ms`,
  `:state_fun` and `:available_fun` (Home Assistant, for live readings and
  tests), `:updates_fun` (Home Assistant's update entities),
  `:solar_forecast_fun` (Home Assistant's solar forecast), `:backup_fun`
  (makes a backup, default `OpgewektAgent.Backup.run/2`), `:install_fun`
  (installs an update, default `OpgewektAgent.UpdateInstall.run/1`), `:activate` (runs a mode script, default `OpgewektAgent.HA.activate/1`),
  `:set_number` and `:switch` (write a number or a switch, default `OpgewektAgent.HA`),
  `:task_supervisor`, `:mode_test` (timings for `BatteryModes`),
  `:test_mode` (Slipstream's test mode, see `Slipstream.SocketTest`) and
  `:name`.
  """
  def start_link(opts) do
    Slipstream.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl Slipstream
  def init(opts) do
    socket =
      new_socket()
      |> assign(
        options: Keyword.fetch!(opts, :options),
        store: Keyword.get(opts, :store, Store),
        status: Keyword.get(opts, :status, Status),
        registration: Keyword.get(opts, :registration, Registration),
        serial_files: Keyword.get(opts, :serial_files),
        test_mode?: Keyword.get(opts, :test_mode, false),
        session: nil,
        pending: %{},
        heartbeat_timer: nil,
        heartbeat_interval: 30,
        unavailable_attempts: 0,
        reregistering?: false,
        tests: %{},
        idle_check: nil,
        telemetry: Keyword.get(opts, :telemetry, OpgewektAgent.Telemetry),
        events: Keyword.get(opts, :events, OpgewektAgent.Events),
        # channel => %{ref, id, timer} while a message waits for its reply
        outbox: %{},
        reply_timeout_ms: Keyword.get(opts, :reply_timeout_ms, @reply_timeout_ms),
        state_fun: Keyword.get(opts, :state_fun, &OpgewektAgent.HA.state/1),
        available_fun: Keyword.get(opts, :available_fun, &OpgewektAgent.HA.available?/0),
        battery_reports: Keyword.get(opts, :battery_reports, &OpgewektAgent.HA.battery_reports/1),
        updates_fun: Keyword.get(opts, :updates_fun, &OpgewektAgent.HA.updates/0),
        solar_forecast_fun:
          Keyword.get(opts, :solar_forecast_fun, fn -> OpgewektAgent.SolarForecast.latest() end),
        # Makes and uploads a backup (OpgewektAgent.Backup.run/2); {monitor, id} while it runs
        backup_fun: Keyword.get(opts, :backup_fun, &OpgewektAgent.Backup.run/2),
        backup_task: nil,
        marketplace_command: Keyword.get(opts, :marketplace_command, &OpgewektAgent.HA.command/1),
        install_fun: Keyword.get(opts, :install_fun, &OpgewektAgent.UpdateInstall.run/1),
        # Live readings while someone watches: until (monotonic ms), every (ms)
        live_until: nil,
        live_interval: 2_000,
        live_timer: nil,
        activate: Keyword.get(opts, :activate, &OpgewektAgent.HA.activate/1),
        set_number: Keyword.get(opts, :set_number, &OpgewektAgent.HA.set_number/2),
        switch: Keyword.get(opts, :switch, &OpgewektAgent.HA.switch/2),
        task_supervisor: Keyword.get(opts, :task_supervisor, OpgewektAgent.TaskSupervisor),
        mode_test: Keyword.get(opts, :mode_test, []),
        control_server: Keyword.get(opts, :control_server, OpgewektAgent.Control)
      )

    {:ok, socket, {:continue, :start}}
  end

  @impl Slipstream
  def handle_continue(:start, socket) do
    hardware_id =
      case socket.assigns.serial_files do
        nil -> Identity.hardware_id(socket.assigns.store)
        files -> Identity.hardware_id(socket.assigns.store, files)
      end

    status(socket, %{
      hardware_id: hardware_id,
      name: Store.get(socket.assigns.store, :name),
      control: socket.assigns.options.control
    })

    remember_interrupted(socket.assigns.store)
    socket = socket |> assign(:hardware_id, hardware_id) |> restore_device()

    case Store.get(socket.assigns.store, :credentials) do
      %{"token" => _} = credentials -> {:noreply, connect_with(socket, credentials)}
      _ -> {:noreply, register(socket)}
    end
  end

  ## Registration

  defp register(socket) do
    %{options: options, hardware_id: hardware_id} = socket.assigns

    if OpgewektAgent.Options.configured?(options) do
      status(socket, %{connection: :registering, problem: nil})

      case socket.assigns.registration.register(
             options.platform_url,
             options.provisioning_secret,
             hardware_id
           ) do
        {:ok, %{"box_id" => box_id, "token" => token} = registration} ->
          Logger.info("Registered as box #{box_id}")
          credentials = %{"box_id" => box_id, "token" => token, "hardware_id" => hardware_id}

          claim = %{
            "code" => registration["claim_code"],
            "expires_at" => registration["claim_code_expires_at"]
          }

          :ok = Store.put(socket.assigns.store, :credentials, credentials)
          :ok = Store.put(socket.assigns.store, :claim, claim)
          name = store_name(socket, registration["name"])
          status(socket, %{claim: claim, name: name})
          connect_with(assign(socket, unavailable_attempts: 0), credentials)

        {:error, reason} ->
          retry_registration(socket, reason)
      end
    else
      Logger.warning("No provisioning secret set; waiting for the add-on configuration")

      status(socket, %{
        connection: :not_configured,
        problem: "Enter the provisioning secret in the add-on configuration."
      })

      socket
    end
  end

  # The name belongs to the Pi and survives registering again; an older
  # platform doesn't send one
  defp store_name(socket, name) when is_binary(name) do
    :ok = Store.put(socket.assigns.store, :name, name)
    name
  end

  defp store_name(socket, _name), do: Store.get(socket.assigns.store, :name)

  defp retry_registration(socket, reason) do
    {problem, delay, socket} =
      case reason do
        :invalid_secret ->
          {"The provisioning secret is not valid. Check it in the add-on configuration.",
           @retry_registration_ms, socket}

        :already_claimed ->
          {"This box is still linked to an installation. Ask Opgewekt to release it.",
           @retry_registration_ms, socket}

        :other_installer ->
          {"This box belongs to another installer company. Use that company's secret.",
           @retry_registration_ms, socket}

        {:invalid, errors} ->
          {"The platform refused the registration: #{inspect(errors)}", @retry_registration_ms,
           socket}

        {:rate_limited, seconds} ->
          {"Too many registration attempts; retrying in #{seconds} s.", seconds * 1_000, socket}

        {:unavailable, detail} ->
          attempts = socket.assigns.unavailable_attempts
          delay = Enum.at(@retry_unavailable_ms, attempts, List.last(@retry_unavailable_ms))
          Logger.debug("Registration failed: #{inspect(detail)}")

          {"The platform can't be reached; retrying.", delay,
           assign(socket, :unavailable_attempts, attempts + 1)}
      end

    Logger.warning("Registration failed: #{problem}")
    status(socket, %{connection: :disconnected, problem: problem})
    Process.send_after(self(), :register, delay)
    socket
  end

  ## Connection

  defp connect_with(socket, credentials) do
    store = socket.assigns.store

    session =
      Session.new(credentials, %{
        name: Store.get(store, :name),
        claim: Store.get(store, :claim),
        config: Store.get(store, :config),
        plan: Store.get(store, :plan),
        tests: Store.get(store, :tests),
        control: socket.assigns.options.control
      })

    status(socket, %{
      box_id: session.box_id,
      claim: session.claim,
      config_version: session.config_version,
      plan_version: session.plan_version
    })

    socket
    |> assign(session: session, reregistering?: false)
    |> connect!(
      uri: websocket_uri(socket.assigns.options.platform_url),
      # The token travels in the handshake, never in the URL
      headers: [
        {"sec-websocket-protocol",
         "phoenix, base64url.bearer.phx." <>
           Base.encode64(credentials["token"], padding: false)}
      ],
      json_parser: JSON,
      reconnect_after_msec: @reconnect_after_msec,
      rejoin_after_msec: @reconnect_after_msec,
      test_mode?: socket.assigns.test_mode?
    )
  end

  @doc "The box websocket URL for a platform URL."
  def websocket_uri(platform_url) do
    uri = URI.parse(platform_url)
    scheme = if uri.scheme == "https", do: "wss", else: "ws"
    URI.to_string(%{uri | scheme: scheme, path: "/box/websocket", query: nil})
  end

  @impl Slipstream
  def handle_connect(socket) do
    session = %{socket.assigns.session | ha_version: OpgewektAgent.HA.version()}

    {:ok,
     socket
     |> assign(:session, session)
     |> join(Session.topic(session), Session.join_params(session))}
  end

  @impl Slipstream
  def handle_join(_topic, reply, socket) do
    {session, actions} = Session.joined(socket.assigns.session, reply)

    socket =
      socket
      |> assign(session: session, heartbeat_interval: Map.get(reply, "heartbeat_interval_s", 30))
      |> schedule_heartbeat()

    status(socket, %{problem: nil})
    {:ok, perform(socket, actions)}
  end

  @impl Slipstream
  def handle_message(_topic, event, payload, socket) do
    {session, actions} = Session.handle(socket.assigns.session, event, payload)
    {:ok, perform(assign(socket, :session, session), actions)}
  end

  @impl Slipstream
  def handle_reply(ref, reply, socket) do
    {event, pending} = Map.pop(socket.assigns.pending, ref)
    socket = assign(socket, :pending, pending)

    case event do
      {:outbox, channel} -> {:ok, delivered(socket, channel, ref, reply)}
      _ -> {:ok, session_reply(socket, event, reply)}
    end
  end

  defp session_reply(socket, event, reply) do
    if event do
      {session, actions} = Session.reply(socket.assigns.session, event, reply)
      perform(assign(socket, :session, session), actions)
    else
      socket
    end
  end

  # The token was replaced or the box released while connecting: start over
  @impl Slipstream
  def handle_topic_close(_topic, {:failed_to_join, %{"reason" => "unauthorized"}}, socket) do
    {:ok, reregister(socket)}
  end

  def handle_topic_close(_topic, {:failed_to_join, reply}, socket) do
    problem =
      case reply do
        %{"reason" => "upgrade_required"} -> "The platform needs a newer add-on version."
        %{"reason" => reason} -> "The platform refused the connection (#{reason})."
        other -> "The platform refused the connection: #{inspect(other)}"
      end

    Logger.error(problem)
    status(socket, %{connection: :disconnected, problem: problem})
    Process.send_after(self(), :rejoin, @retry_join_ms)
    {:ok, socket |> cancel_heartbeat() |> reset_outbox()}
  end

  def handle_topic_close(topic, _reason, socket) do
    socket = reset_outbox(socket)
    {:ok, rejoin(socket, topic, Session.join_params(socket.assigns.session))}
  end

  # 403 on connect: the platform no longer knows the token (released while
  # offline, or registered again elsewhere)
  @impl Slipstream
  def handle_disconnect({:error, {:upgrade_failure, %{status_code: 403}}}, socket) do
    Logger.warning("The platform no longer accepts the box token; registering again")
    {:ok, reregister(socket)}
  end

  def handle_disconnect(:client_disconnect_requested, socket), do: {:ok, socket}

  def handle_disconnect(reason, socket) do
    Logger.info("Disconnected from the platform (#{inspect(reason)}); reconnecting")
    status(socket, %{connection: :disconnected})
    socket = socket |> cancel_heartbeat() |> reset_outbox()

    case reconnect(socket) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} -> {:stop, reason, socket}
    end
  end

  ## Timers

  @impl Slipstream
  def handle_info(:heartbeat, socket) do
    session = %{
      socket.assigns.session
      | ha_version: OpgewektAgent.HA.version(),
        edge_mode: edge_mode(socket)
    }

    socket = assign(socket, :session, session)

    socket =
      socket
      |> perform([{:push, "heartbeat", Session.heartbeat(session)}])
      |> perform(Session.renew_claim(session, DateTime.utc_now()))
      |> schedule_heartbeat()

    {:noreply, socket}
  end

  def handle_info(:register, socket), do: {:noreply, register(socket)}

  # Live readings, while the platform keeps asking for them
  def handle_info(:live_tick, socket) do
    socket = assign(socket, :live_timer, nil)
    now = System.monotonic_time(:millisecond)

    if socket.assigns.live_until && now < socket.assigns.live_until do
      socket = send_live(socket)
      timer = Process.send_after(self(), :live_tick, socket.assigns.live_interval)
      {:noreply, assign(socket, :live_timer, timer)}
    else
      {:noreply, assign(socket, :live_until, nil)}
    end
  end

  # Telemetry sealed a minute, or an event was recorded
  def handle_info({:outbox_ready, channel}, socket), do: {:noreply, deliver(socket, channel)}
  def handle_info({:deliver, channel}, socket), do: {:noreply, deliver(socket, channel)}

  # No reply in time: send the same again
  def handle_info({:outbox_timeout, channel, ref}, socket) do
    case socket.assigns.outbox do
      %{^channel => %{ref: ^ref}} ->
        Logger.info("No reply to #{channel}; sending it again")
        socket = assign(socket, :outbox, Map.delete(socket.assigns.outbox, channel))
        {:noreply, deliver(socket, channel)}

      _ ->
        {:noreply, socket}
    end
  end

  # One sample of a running reading test; the last one finishes it. While
  # Home Assistant's states aren't current (just reconnected), wait
  def handle_info({:sample_test, test_id}, socket) do
    case socket.assigns.tests do
      %{^test_id => _} ->
        if socket.assigns.available_fun.() do
          sample_test(socket, test_id)
        else
          {_count, interval} = OpgewektAgent.Commissioning.plan()
          Process.send_after(self(), {:sample_test, test_id}, interval)
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Home Assistant's states arrived, or its inventory or updates changed
  def handle_info({:home_assistant, event}, socket)
      when event in [:ha_ready, :inventory_changed, :updates_changed] do
    socket =
      if event == :ha_ready and not writing?(socket), do: restore_device(socket), else: socket

    action = if event == :updates_changed, do: :send_updates, else: :send_inventory

    if socket.assigns.session && joined?(socket, Session.topic(socket.assigns.session)),
      do: {:noreply, perform(socket, [action])},
      else: {:noreply, socket}
  end

  # Home Assistant's solar forecast changed, or it is time to send it again
  def handle_info({:solar_forecast, :changed}, socket) do
    if socket.assigns.session && joined?(socket, Session.topic(socket.assigns.session)),
      do: {:noreply, perform(socket, [:send_solar_forecast])},
      else: {:noreply, socket}
  end

  def handle_info({:perform, action}, socket) do
    if socket.assigns.session && joined?(socket, Session.topic(socket.assigns.session)),
      do: {:noreply, perform(socket, [action])},
      else: {:noreply, socket}
  end

  # A battery_modes test finished
  def handle_info({ref, {status, result}}, socket) when is_reference(ref) do
    case find_mode_test(socket, ref) do
      {test_id, test} ->
        Process.demonitor(ref, [:flush])

        socket =
          cond do
            test.restore["sbse"] &&
                (result["idle_verified"] == true or result["reason"] == "missing_power_reports") ->
              # Already verified by the runner, or declined before any write.
              release_test(socket, test.restore)

            result["started"] == false ->
              put_back(socket, Map.delete(test.restore, "switch_off"))

            true ->
              restore_device(socket)
          end

        {:noreply, finish_mode_test(socket, test_id, status, result)}

      nil ->
        {:noreply, socket}
    end
  end

  # A backup ended
  def handle_info({:backup_finished, id, result}, socket) do
    socket =
      case socket.assigns.backup_task do
        {ref, ^id} ->
          Process.demonitor(ref, [:flush])
          assign(socket, :backup_task, nil)

        _ ->
          socket
      end

    {session, actions} = Session.backup_finished(socket.assigns.session, id, result)
    {:noreply, perform(assign(socket, :session, session), actions)}
  end

  # An update install ended
  def handle_info({:install_finished, install, result}, socket) do
    {session, actions} = Session.install_finished(socket.assigns.session, install, result)
    {:noreply, perform(assign(socket, :session, session), actions)}
  end

  # The backup task crashed
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{assigns: %{backup_task: {ref, id}}} = socket
      ) do
    Logger.error("Backup crashed: #{inspect(reason)}")
    socket = assign(socket, :backup_task, nil)
    {session, actions} = Session.backup_finished(socket.assigns.session, id, {:error, "crashed"})
    {:noreply, perform(assign(socket, :session, session), actions)}
  end

  # A battery_modes test crashed: give the battery back to the inverter
  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    case find_mode_test(socket, ref) do
      {test_id, test} ->
        Logger.error("Battery mode test crashed: #{inspect(reason)}")
        socket = put_back(socket, test.restore)
        {:noreply, finish_mode_test(socket, test_id, "failed", %{"reason" => "crashed"})}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info({:verify_idle, token}, %{assigns: %{idle_check: {token, proof}}} = socket) do
    restore = Store.get(socket.assigns.store, :test_restore)

    reports =
      if socket.assigns.available_fun.(),
        do: socket.assigns.battery_reports.(restore["sbse"]),
        else: %{}

    proof = SunnyBoyIdle.observe(proof, restore["sbse"], reports, DateTime.utc_now())

    if proof.confirmed? do
      {:noreply, release_test(socket, restore)}
    else
      {:noreply, verify_later(socket, proof)}
    end
  end

  def handle_info(:rejoin, socket) do
    session = socket.assigns.session
    {:noreply, rejoin(socket, Session.topic(session), Session.join_params(session))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp sample_test(socket, test_id) do
    case socket.assigns.tests do
      %{^test_id => %{run: run, samples: samples}} ->
        samples = [OpgewektAgent.Commissioning.sample(run) | samples]
        {count, interval} = OpgewektAgent.Commissioning.plan()

        if length(samples) >= count do
          result = OpgewektAgent.Commissioning.evaluate(run, Enum.reverse(samples))
          {session, actions} = Session.test_finished(socket.assigns.session, result)

          socket =
            socket
            |> assign(session: session, tests: Map.delete(socket.assigns.tests, test_id))
            |> perform(actions)

          {:noreply, socket}
        else
          Process.send_after(self(), {:sample_test, test_id}, interval)
          tests = Map.put(socket.assigns.tests, test_id, %{run: run, samples: samples})
          {:noreply, assign(socket, :tests, tests)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  defp edge_mode(socket) do
    case socket.assigns.control_server do
      nil ->
        "unknown"

      server ->
        if GenServer.whereis(server), do: OpgewektAgent.Control.edge_mode(server), else: "unknown"
    end
  end

  # The controlled charger's state, from the control loop
  defp ev_live(socket) do
    case socket.assigns.control_server do
      nil -> []
      server -> if GenServer.whereis(server), do: OpgewektAgent.Control.ev_live(server), else: []
    end
  end

  defp schedule_heartbeat(socket) do
    socket = cancel_heartbeat(socket)
    timer = Process.send_after(self(), :heartbeat, socket.assigns.heartbeat_interval * 1_000)
    assign(socket, :heartbeat_timer, timer)
  end

  defp cancel_heartbeat(socket) do
    if timer = socket.assigns.heartbeat_timer, do: Process.cancel_timer(timer)
    assign(socket, :heartbeat_timer, nil)
  end

  ## Actions

  defp perform(socket, actions), do: Enum.reduce(actions, socket, &perform_one/2)

  defp perform_one({:push, event, payload}, socket) do
    case push(socket, Session.topic(socket.assigns.session), event, payload) do
      {:ok, ref} -> assign(socket, :pending, Map.put(socket.assigns.pending, ref, event))
      {:error, _reason} -> socket
    end
  end

  defp perform_one({:store, key, value}, socket) do
    case Store.put(socket.assigns.store, key, value) do
      :ok -> :ok
      {:error, reason} -> Logger.error("Can't store #{key}: #{inspect(reason)}")
    end

    socket
  end

  defp perform_one({:status, changes}, socket) do
    status(socket, changes)
    socket
  end

  defp perform_one({:log, level, text}, socket) do
    Logger.log(level, text)
    socket
  end

  defp perform_one(:send_inventory, socket) do
    case socket.assigns.session do
      %Session{site_id: site_id} when is_binary(site_id) ->
        case OpgewektAgent.HA.inventory() do
          %{hash: hash, entities: entities} ->
            perform_one({:push, "inventory", %{"hash" => hash, "entities" => entities}}, socket)

          nil ->
            # Sent once Home Assistant's states arrive (:ha_ready)
            socket
        end

      _ ->
        socket
    end
  end

  defp perform_one(:send_updates, socket) do
    case socket.assigns.session do
      %Session{site_id: site_id} when is_binary(site_id) ->
        case socket.assigns.updates_fun.() do
          %{hash: hash, updates: updates} ->
            perform_one({:push, "updates", %{"hash" => hash, "updates" => updates}}, socket)

          nil ->
            # Sent once they settle (:updates_changed)
            socket
        end

      _ ->
        socket
    end
  end

  defp perform_one(:send_solar_forecast, socket) do
    case socket.assigns.session do
      %Session{site_id: site_id} when is_binary(site_id) ->
        case socket.assigns.solar_forecast_fun.() do
          %{hash: hash, forecasts: forecasts} ->
            perform_one(
              {:push, "solar_forecast", %{"hash" => hash, "forecasts" => forecasts}},
              socket
            )

          nil ->
            # Sent once Home Assistant answers ({:solar_forecast, :changed})
            socket
        end

      _ ->
        socket
    end
  end

  defp perform_one({:later, ms, action}, socket) do
    Process.send_after(self(), {:perform, action}, ms)
    socket
  end

  defp perform_one({:run_backup, %{"backup_id" => id} = run}, socket) do
    link = self()
    %{backup_fun: backup_fun, store: store, options: options} = socket.assigns

    opts = [
      platform_url: options.platform_url,
      token: Store.get(store, :credentials)["token"],
      data_dir: OpgewektAgent.data_dir(),
      ha_version: OpgewektAgent.HA.version()
    ]

    {:ok, pid} =
      Task.Supervisor.start_child(socket.assigns.task_supervisor, fn ->
        send(link, {:backup_finished, id, backup_fun.(run, opts)})
      end)

    assign(socket, :backup_task, {Process.monitor(pid), id})
  end

  # Home Assistant's call can take minutes, or never answer (Core restarts)
  defp perform_one({:marketplace, id, action}, socket) do
    link = self()
    command = socket.assigns.marketplace_command

    Task.Supervisor.start_child(socket.assigns.task_supervisor, fn ->
      status = OpgewektAgent.Marketplace.run(action, command)
      payload = %{"request_id" => id, "status" => status}
      send(link, {:perform, {:push, "marketplace_warning_result", payload}})
    end)

    socket
  end

  defp perform_one({:run_install, install}, socket) do
    link = self()
    install_fun = socket.assigns.install_fun

    {:ok, _pid} =
      Task.Supervisor.start_child(socket.assigns.task_supervisor, fn ->
        result =
          try do
            install_fun.(install)
          rescue
            error ->
              Logger.error("Update install crashed: #{Exception.message(error)}")
              {:error, "crashed"}
          end

        send(link, {:install_finished, install, result})
      end)

    socket
  end

  defp perform_one({:run_reading_test, %{"test_id" => test_id} = run}, socket) do
    send(self(), {:sample_test, test_id})
    assign(socket, :tests, Map.put(socket.assigns.tests, test_id, %{run: run, samples: []}))
  end

  defp perform_one({:run_mode_test, %{"test_id" => test_id} = run}, socket) do
    cond do
      Map.has_key?(socket.assigns.tests, test_id) ->
        socket

      writing?(socket) or not is_nil(Store.get(socket.assigns.store, :test_restore)) ->
        finish_mode_test(socket, test_id, "failed", %{"reason" => "commissioning_busy"})

      true ->
        start_mode_test(socket, run)
    end
  end

  defp perform_one({:cancel_test, test_id}, socket) do
    socket =
      case socket.assigns.tests[test_id] do
        %{task: task, restore: restore} ->
          Task.shutdown(task, :brutal_kill)
          put_back(socket, restore)

        _ ->
          socket
      end

    assign(socket, :tests, Map.delete(socket.assigns.tests, test_id))
  end

  defp perform_one({:live, interval_ms, duration_ms}, socket) do
    socket =
      assign(socket,
        live_until: System.monotonic_time(:millisecond) + duration_ms,
        live_interval: interval_ms
      )

    # Starts at once; a running loop just continues for longer
    if socket.assigns.live_timer do
      socket
    else
      send(self(), :live_tick)
      assign(socket, :live_timer, :starting)
    end
  end

  defp perform_one(:deliver, socket), do: Enum.reduce(Outbox.channels(), socket, &deliver(&2, &1))

  defp perform_one(:reregister, socket), do: reregister(socket)

  defp number_state(socket, entity_id) do
    with %{"state" => value} <- socket.assigns.state_fun.(entity_id),
         {number, _} <- Float.parse(value) do
      number
    else
      _ -> nil
    end
  end

  ## Battery modes

  defp writing?(socket),
    do: Enum.any?(socket.assigns.tests, fn {_, test} -> Map.has_key?(test, :task) end)

  defp start_mode_test(socket, %{"test_id" => test_id} = run) do
    alias OpgewektAgent.Commissioning.{BatteryModes, EvCurrentLimit}

    # What puts the device back: the battery's normal mode, or the car's
    # current as it is now
    prepared =
      case run["test_type"] do
        "ev_current_limit" ->
          with {:ok, entity} <- EvCurrentLimit.prepare(run) do
            case number_state(socket, entity) do
              nil ->
                {:error, "no_current_limit"}

              value ->
                restore = %{"entity_id" => entity, "value" => round(value)}

                # A car the test starts is stopped again, also after a restart
                restore =
                  case EvCurrentLimit.start_switch(run, socket.assigns.state_fun) do
                    nil -> restore
                    switch -> Map.put(restore, "switch_off", switch)
                  end

                {:ok, EvCurrentLimit, restore}
            end
          end

        _ ->
          with {:ok, normal, _modes} <- BatteryModes.prepare(run),
               do: {:ok, BatteryModes, %{"entity_id" => normal}}
      end

    case prepared do
      {:ok, runner, restore} ->
        # If the box restarts mid-test, the device is put back on start
        asset_id = run["asset_id"] || get_in(run, ["asset", "id"])

        restore =
          Map.merge(restore, %{
            "test_type" => run["test_type"],
            "test_id" => test_id,
            "asset_id" => asset_id
          })

        restore =
          if runner == BatteryModes and get_in(run, ["asset", "adapter"]) == "sma_sbse" do
            Map.put(
              restore,
              "sbse",
              Map.take(run["asset"]["entities"], ~w(power_charge power_discharge))
            )
          else
            restore
          end

        :ok = Store.put(socket.assigns.store, :test_restore, restore)
        control(socket, :pause, asset_id)
        opts = mode_test_opts(socket, run) |> owned_writes(self())

        task =
          Task.Supervisor.async_nolink(socket.assigns.task_supervisor, fn ->
            runner.run(run, opts)
          end)

        tests =
          Map.put(socket.assigns.tests, test_id, %{
            task: task,
            restore: restore
          })

        assign(socket, :tests, tests)

      {:error, reason} ->
        finish_mode_test(socket, test_id, "failed", %{"reason" => reason})
    end
  end

  # A supervised task can outlive a crashed link. Only the replacement
  # link may restore the device; the old task must never write again.
  defp owned_writes(opts, owner) do
    for {key, fun} <- opts do
      case key do
        :activate ->
          {key, fn id -> if Process.alive?(owner), do: fun.(id), else: {:error, :orphan} end}

        k when k in [:activate_with, :set_number, :switch] ->
          {key,
           fn id, arg -> if Process.alive?(owner), do: fun.(id, arg), else: {:error, :orphan} end}

        _ ->
          {key, fun}
      end
    end
  end

  defp mode_test_opts(socket, run) do
    asset = Map.put_new(run["asset"] || %{}, "id", run["asset_id"] || "asset")
    sources = OpgewektAgent.Telemetry.Sources.from_config(%{"payload" => %{"assets" => [asset]}})
    state_fun = socket.assigns.state_fun
    safety = get_in(Store.get(socket.assigns.store, :config), ["payload", "safety"]) || %{}

    reading = fn metric ->
      fn ->
        case Enum.find(sources, &(&1.metric == metric)) do
          nil -> :missing
          source -> OpgewektAgent.Telemetry.Sources.value(source, state_fun)
        end
      end
    end

    Keyword.merge(
      [
        activate: socket.assigns.activate,
        activate_with: &OpgewektAgent.HA.activate/2,
        min_soc: safety["min_soc_pct"],
        cap_w: safety["max_grid_import_w"],
        available?: socket.assigns.available_fun,
        battery_reports: socket.assigns.battery_reports,
        set_number: socket.assigns.set_number,
        switch: socket.assigns.switch,
        state_fun: state_fun,
        power: reading.("power"),
        soc: reading.("soc"),
        sleep: &Process.sleep/1,
        log: &Logger.info/1
      ],
      socket.assigns.mode_test
    )
  end

  defp find_mode_test(socket, ref) do
    Enum.find(socket.assigns.tests, fn
      {_id, %{task: %Task{ref: ^ref}}} -> true
      _ -> false
    end)
  end

  # Tells the control loop to leave a device alone during its test, or to
  # take it back
  defp control(socket, action, asset_id) when is_binary(asset_id) do
    case socket.assigns.control_server do
      nil ->
        :ok

      server ->
        if GenServer.whereis(server), do: apply(OpgewektAgent.Control, action, [server, asset_id])
    end

    :ok
  end

  defp control(_socket, _action, _asset_id), do: :ok

  defp finish_mode_test(socket, test_id, status, result) do
    socket = assign(socket, :tests, Map.delete(socket.assigns.tests, test_id))
    result = %{"test_id" => test_id, "status" => status, "result" => result}
    {session, actions} = Session.test_finished(socket.assigns.session, result)
    socket |> assign(:session, session) |> perform(actions)
  end

  # Puts the device back now; remembers it for after a restart until it
  # worked
  defp put_back(socket, restore) do
    :ok = Store.put(socket.assigns.store, :test_restore, restore)
    restore_device(socket)
  end

  # A test was interrupted (crash, restart, cancel): the battery back to
  # its normal mode, or the car's current back to what it was, as soon as
  # Home Assistant can take it
  defp restore_device(socket) do
    test = Store.get(socket.assigns.store, :test_restore)
    restore = test || Store.get(socket.assigns.store, :restore)

    if restore && socket.assigns.available_fun.() do
      entity_id = restore["entity_id"]

      result =
        case restore do
          %{"value" => value} ->
            with :ok <- socket.assigns.set_number.(entity_id, value),
                 do: switch_off(socket, restore["switch_off"])

          _ ->
            socket.assigns.activate.(entity_id)
        end

      case result do
        :ok when is_map_key(restore, "sbse") ->
          Logger.warning("SBSE control paused until two fresh idle reports arrive")
          verify_later(socket, SunnyBoyIdle.new(DateTime.utc_now()))

        :ok when not is_nil(test) ->
          release_test(socket, restore)

        :ok ->
          :ok = Store.put(socket.assigns.store, :restore, nil)
          socket

        {:error, reason} ->
          Logger.error("Can't put #{entity_id} back after a test: #{inspect(reason)}")
          assign(socket, :idle_check, nil)
      end
    else
      socket
    end
  end

  defp verify_later(socket, proof) do
    token = make_ref()
    Process.send_after(self(), {:verify_idle, token}, 2_000)
    assign(socket, :idle_check, {token, proof})
  end

  defp release_test(socket, restore) do
    :ok = Store.put(socket.assigns.store, :test_restore, nil)
    control(socket, :resume, restore["asset_id"])
    assign(socket, :idle_check, nil)
  end

  # A replay after a crash must not repeat a device test, even when the
  # interrupted restore succeeds before the platform reconnects.
  defp remember_interrupted(store) do
    case Store.get(store, :test_restore) do
      %{"test_id" => id} ->
        tests = Store.get(store, :tests) || %{}

        result = %{
          "test_id" => id,
          "status" => "failed",
          "result" => %{"reason" => "interrupted"}
        }

        :ok = Store.put(store, :tests, Map.put_new(tests, id, result))

      _ ->
        :ok
    end
  end

  defp switch_off(_socket, nil), do: :ok
  defp switch_off(socket, switch), do: socket.assigns.switch.(switch, false)

  ## Live readings

  # Fire and forget: a lost message is replaced by the next one
  defp send_live(socket) do
    with %Session{site_id: site_id} = session when is_binary(site_id) <- socket.assigns.session,
         true <- joined?(socket, Session.topic(session)),
         true <- socket.assigns.available_fun.() do
      readings =
        socket.assigns.store
        |> Store.get(:config)
        |> OpgewektAgent.Telemetry.Sources.from_config()
        |> OpgewektAgent.Telemetry.Sources.live(socket.assigns.state_fun)

      payload =
        case ev_live(socket) do
          [] -> %{"readings" => readings}
          ev -> %{"readings" => readings, "ev" => ev}
        end

      push(socket, Session.topic(session), "live", payload)
    end

    socket
  end

  ## Telemetry and events

  defp deliver(socket, channel) do
    with %Session{site_id: site_id} = session when is_binary(site_id) <- socket.assigns.session,
         false <- Map.has_key?(socket.assigns.outbox, channel),
         true <- joined?(socket, Session.topic(session)),
         {:ok, item} <- checkout(socket, channel),
         {:ok, ref} <-
           push(socket, Session.topic(session), channel, Outbox.payload(channel, item)) do
      timer =
        Process.send_after(
          self(),
          {:outbox_timeout, channel, ref},
          socket.assigns.reply_timeout_ms
        )

      entry = %{ref: ref, id: Outbox.id(channel, item), timer: timer}

      assign(socket,
        pending: Map.put(socket.assigns.pending, ref, {:outbox, channel}),
        outbox: Map.put(socket.assigns.outbox, channel, entry)
      )
    else
      _ -> socket
    end
  end

  defp checkout(socket, "telemetry"),
    do: call(socket.assigns.telemetry, &OpgewektAgent.Telemetry.checkout/1)

  defp checkout(socket, "events") do
    case call(socket.assigns.events, &OpgewektAgent.Events.checkout/1) do
      {:ok, []} -> :empty
      other -> other
    end
  end

  defp ack(socket, "telemetry", id),
    do: call(socket.assigns.telemetry, &OpgewektAgent.Telemetry.ack(&1, id))

  defp ack(socket, "events", ids),
    do: call(socket.assigns.events, &OpgewektAgent.Events.ack(&1, ids))

  # The servers may be absent (tests) or restarting
  defp call(nil, _fun), do: :empty

  defp call(server, fun) do
    if GenServer.whereis(server) do
      case fun.(server) do
        {:ok, _} = ok -> ok
        :empty -> :empty
        other -> {:ok, other}
      end
    else
      :empty
    end
  catch
    :exit, _ -> :empty
  end

  defp delivered(socket, channel, ref, reply) do
    case socket.assigns.outbox do
      %{^channel => %{ref: ^ref, id: id, timer: timer}} ->
        Process.cancel_timer(timer)
        socket = assign(socket, :outbox, Map.delete(socket.assigns.outbox, channel))
        if line = Outbox.rejections(channel, reply), do: Logger.warning(line)

        case Outbox.outcome(channel, reply) do
          :delivered ->
            more_after(socket, channel, ack(socket, channel, id))

          {:retry_in, ms} ->
            Logger.info("#{channel}: rate limited, sending again in #{div(ms, 1_000)} s")
            Process.send_after(self(), {:deliver, channel}, ms)
            socket

          :hold ->
            socket

          {:dropped, reason} ->
            Logger.warning("The platform refused #{channel} (#{reason}); dropping it")
            more_after(socket, channel, ack(socket, channel, id))
        end

      _ ->
        socket
    end
  end

  defp more_after(socket, channel, {:ok, true}) do
    Process.send_after(self(), {:deliver, channel}, @next_after_ms[channel])
    socket
  end

  defp more_after(socket, _channel, _more), do: socket

  # Replies to what was sent before a disconnect never come
  defp reset_outbox(socket) do
    for {_channel, %{timer: timer}} <- socket.assigns.outbox, do: Process.cancel_timer(timer)
    assign(socket, :outbox, %{})
  end

  # Released: everything the box knew about its installation goes; the
  # hardware id stays, so the platform recognises the box
  defp reregister(%{assigns: %{reregistering?: true}} = socket), do: socket

  defp reregister(socket) do
    store = socket.assigns.store
    for key <- [:credentials, :claim, :config, :plan], do: :ok = Store.put(store, key, nil)

    # Samples and events of the old installation don't belong to a new one
    call(socket.assigns.telemetry, &OpgewektAgent.Telemetry.clear/1)
    call(socket.assigns.events, &OpgewektAgent.Events.clear/1)

    status(socket, %{
      connection: :registering,
      site_id: nil,
      claim: nil,
      box_id: nil,
      config_version: nil,
      plan_version: nil,
      plan_expires_at: nil
    })

    socket =
      socket |> cancel_heartbeat() |> reset_outbox() |> assign(reregistering?: true, pending: %{})

    socket = if connected?(socket), do: disconnect(socket), else: socket
    Process.send_after(self(), :register, 1_000)
    socket
  end

  defp status(socket, changes), do: Status.update(socket.assigns.status, changes)
end
