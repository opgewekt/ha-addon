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
    * `:reregister` - the box was released: forget the token, register again

  Until the control loop exists (M19) the box doesn't steer anything: it
  reports `edge_mode` `unknown`, acknowledges configs and plans once they
  are stored, and refuses commissioning tests with reason `control_off`.
  """

  defstruct [
    :box_id,
    :hardware_id,
    :site_id,
    :claim,
    :config_version,
    :plan_version,
    ha_version: nil
  ]

  @type t :: %__MODULE__{}
  @type action ::
          {:push, String.t(), map()}
          | {:store, atom(), term()}
          | {:status, map()}
          | {:log, :info | :warning | :error, String.t()}
          | :send_inventory
          | :reregister

  @protocol 1

  # Renew the claim code when it expires within this many seconds
  @claim_renew_margin 3_600

  @doc """
  A session from the stored state: credentials, claim code, config and plan.
  """
  def new(%{"box_id" => box_id, "hardware_id" => hardware_id}, stored \\ %{}) do
    %__MODULE__{
      box_id: box_id,
      hardware_id: hardware_id,
      claim: stored[:claim],
      config_version: get_in(stored, [:config, "version"]),
      plan_version: get_in(stored, [:plan, "version"])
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
      "edge_mode" => "unknown",
      "applied_config_version" => session.config_version,
      "applied_plan_version" => session.plan_version
    }
  end

  @doc """
  Handles the join reply. A claimed box sends its inventory; an unclaimed
  box renews its claim code when it has none or it expires soon.
  """
  @spec joined(t(), map(), DateTime.t()) :: {t(), [action()]}
  def joined(%__MODULE__{} = session, reply, now \\ DateTime.utc_now()) do
    session = %{session | site_id: reply["site_id"]}

    {session,
     [
       {:status, %{connection: :connected, site_id: session.site_id}},
       {:log, :info, "Connected to the platform" <> linked(session)}
     ] ++ renew_claim(session, now) ++ if(session.site_id, do: [:send_inventory], else: [])}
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
       :send_inventory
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
    {session,
     [
       {:log, :warning, "Refusing commissioning test #{run["test_type"]}: control is off"},
       {:push, "commissioning_result",
        %{"test_id" => test_id, "status" => "failed", "result" => %{"reason" => "control_off"}}}
     ]}
  end

  def handle(session, "commissioning_cancelled", _payload), do: {session, []}

  def handle(session, "inventory_request", _payload),
    do: {session, [{:log, :info, "Inventory requested"}, :send_inventory]}

  def handle(session, "released", _payload),
    do: {session, [{:log, :warning, "Released by the platform; registering again"}, :reregister]}

  def handle(session, event, _payload),
    do: {session, [{:log, :warning, "Ignoring unknown message #{event}"}]}
end
