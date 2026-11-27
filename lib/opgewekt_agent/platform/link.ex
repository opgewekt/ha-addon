defmodule OpgewektAgent.Platform.Link do
  @moduledoc """
  The connection to the platform: registers the box when it has no token
  yet, then keeps a Phoenix Channels connection (Slipstream) open, sends
  heartbeats and carries out what `OpgewektAgent.Platform.Session` decides.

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
  alias OpgewektAgent.Platform.{Registration, Session}

  @reconnect_after_msec [1_000, 2_000, 5_000, 10_000, 30_000, 60_000]
  @retry_registration_ms 15 * 60 * 1_000
  @retry_unavailable_ms [30_000, 60_000, 120_000, 300_000]
  @retry_join_ms 10 * 60 * 1_000

  @doc """
  Options: `:options` (`OpgewektAgent.Options`), and for tests `:store`,
  `:status`, `:registration` (a module with `register/3`), `:serial_files`,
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
        tests: %{}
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

    status(socket, %{hardware_id: hardware_id})
    socket = assign(socket, :hardware_id, hardware_id)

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
          status(socket, %{claim: claim})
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
        claim: Store.get(store, :claim),
        config: Store.get(store, :config),
        plan: Store.get(store, :plan),
        tests: Store.get(store, :tests)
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

    if event do
      {session, actions} = Session.reply(socket.assigns.session, event, reply)
      {:ok, perform(assign(socket, :session, session), actions)}
    else
      {:ok, socket}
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
    {:ok, cancel_heartbeat(socket)}
  end

  def handle_topic_close(topic, _reason, socket) do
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
    socket = cancel_heartbeat(socket)

    case reconnect(socket) do
      {:ok, socket} -> {:ok, socket}
      {:error, reason} -> {:stop, reason, socket}
    end
  end

  ## Timers

  @impl Slipstream
  def handle_info(:heartbeat, socket) do
    session = %{socket.assigns.session | ha_version: OpgewektAgent.HA.version()}
    socket = assign(socket, :session, session)

    socket =
      socket
      |> perform([{:push, "heartbeat", Session.heartbeat(session)}])
      |> perform(Session.renew_claim(session, DateTime.utc_now()))
      |> schedule_heartbeat()

    {:noreply, socket}
  end

  def handle_info(:register, socket), do: {:noreply, register(socket)}

  # One sample of a running reading test; the last one finishes it
  def handle_info({:sample_test, test_id}, socket) do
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

  # Home Assistant's states arrived, or its inventory changed
  def handle_info({:home_assistant, event}, socket)
      when event in [:ha_ready, :inventory_changed] do
    if socket.assigns.session && joined?(socket, Session.topic(socket.assigns.session)),
      do: {:noreply, perform(socket, [:send_inventory])},
      else: {:noreply, socket}
  end

  def handle_info(:rejoin, socket) do
    session = socket.assigns.session
    {:noreply, rejoin(socket, Session.topic(session), Session.join_params(session))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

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

  defp perform_one({:run_reading_test, %{"test_id" => test_id} = run}, socket) do
    send(self(), {:sample_test, test_id})
    assign(socket, :tests, Map.put(socket.assigns.tests, test_id, %{run: run, samples: []}))
  end

  defp perform_one({:cancel_test, test_id}, socket),
    do: assign(socket, :tests, Map.delete(socket.assigns.tests, test_id))

  defp perform_one(:reregister, socket), do: reregister(socket)

  # Released: everything the box knew about its installation goes; the
  # hardware id stays, so the platform recognises the box
  defp reregister(%{assigns: %{reregistering?: true}} = socket), do: socket

  defp reregister(socket) do
    store = socket.assigns.store
    for key <- [:credentials, :claim, :config, :plan], do: :ok = Store.put(store, key, nil)

    status(socket, %{
      connection: :registering,
      site_id: nil,
      claim: nil,
      box_id: nil,
      config_version: nil,
      plan_version: nil,
      plan_expires_at: nil
    })

    socket = socket |> cancel_heartbeat() |> assign(reregistering?: true, pending: %{})
    socket = if connected?(socket), do: disconnect(socket), else: socket
    Process.send_after(self(), :register, 1_000)
    socket
  end

  defp status(socket, changes), do: Status.update(socket.assigns.status, changes)
end
