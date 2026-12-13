defmodule OpgewektAgent.Status.Page do
  @moduledoc """
  The status page, shown in Home Assistant through ingress (the "Opgewekt"
  panel and the add-on's "Open web UI" button). Read-only: the claim code
  while the box isn't linked, the connection and what the box runs.

  Served by Erlang's built-in `:httpd` on port 8099 (`ingress_port` in
  `addon/config.yaml`), so no web framework is needed. Only Home
  Assistant's ingress proxy (172.30.32.2) and localhost may connect, as Home
  Assistant requires for ingress.
  """

  require Record

  Record.defrecordp(:mod, Record.extract(:mod, from_lib: "inets/include/httpd.hrl"))
  Record.defrecordp(:init_data, Record.extract(:init_data, from_lib: "inets/include/httpd.hrl"))

  @port 8099
  @allowed_peers ["172.30.32.2", "127.0.0.1", "::1"]

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  def start_link(opts) do
    port = Keyword.get(opts, :port, @port)
    root = System.tmp_dir!() |> String.to_charlist()

    :inets.start(
      :httpd,
      [
        port: port,
        server_name: ~c"opgewekt",
        server_root: root,
        document_root: root,
        bind_address: :any,
        modules: [__MODULE__]
      ],
      :stand_alone
    )
  end

  # :httpd calls Module.do/1 for every request; `do` is a keyword in Elixir
  @doc false
  def unquote(:do)(mod_data), do: handle_request(mod_data)

  @doc false
  def handle_request(mod_data) do
    {_port, peer} = mod(mod_data, :init_data) |> init_data(:peername)

    {status, body} =
      if to_string(peer) in @allowed_peers,
        do: {200, render(OpgewektAgent.Status.get(), readings())},
        else: {403, "Forbidden"}

    headers = [
      code: status,
      content_type: ~c"text/html; charset=utf-8",
      content_length: body |> byte_size() |> Integer.to_charlist(),
      cache_control: ~c"no-store"
    ]

    {:proceed, [{:response, {:response, headers, [body]}}]}
  end

  @doc """
  The mapped readings of the applied config: per active device and read
  role, the value in the platform's units, or `:missing`.
  """
  def readings do
    case OpgewektAgent.Store.get(:config) do
      %{"payload" => %{"assets" => assets}} when is_list(assets) ->
        for asset <- assets,
            {role, %{"direction" => "read", "entity_id" => entity_id} = mapping} <-
              Enum.sort(asset["entities"] || %{}) do
          state = OpgewektAgent.HA.state(entity_id)
          value = OpgewektAgent.HA.Reading.value(state && state["state"], mapping)
          %{asset: asset["name"] || asset["kind"], role: role, entity_id: entity_id, value: value}
        end

      _ ->
        []
    end
  end

  @doc "The page for a status map and the mapped readings."
  def render(status, readings \\ []) do
    """
    <!doctype html>
    <html lang="en">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta http-equiv="refresh" content="10">
      <title>Opgewekt</title>
      <style>
        body { font-family: system-ui, sans-serif; margin: 2rem; color: #1c2b26; background: #f6f8f7; }
        main { max-width: 34rem; }
        h1 { font-size: 1.4rem; display: flex; gap: .5rem; align-items: center; }
        .card { background: #fff; border-radius: .75rem; padding: 1.25rem 1.5rem; margin-bottom: 1rem;
                box-shadow: 0 1px 2px rgba(16,24,40,.06); }
        .code { font: 600 2.4rem ui-monospace, monospace; letter-spacing: .15em; color: #0f7a5c; }
        dl { display: grid; grid-template-columns: max-content 1fr; gap: .4rem 1.5rem; margin: 0; }
        dt { color: #5b6b65; }
        dd { margin: 0; }
        .badge { display: inline-block; padding: .1rem .6rem; border-radius: 1rem; font-size: .85rem; }
        .ok { background: #e3f3ed; color: #0b5e47; }
        .wait { background: #fff4d6; color: #7a5600; }
        .bad { background: #fde7e7; color: #9b1c1c; }
        .muted { color: #5b6b65; font-size: .9rem; }
        .name { font: 600 1.1rem ui-monospace, monospace; }
      </style>
    </head>
    <body>
    <main>
      <h1>⚡ Opgewekt</h1>
      #{claim_card(status)}#{problem_card(status)}#{name_card(status)}
      <div class="card">
        <dl>
          <dt>Platform</dt><dd>#{connection_badge(status.connection)}</dd>
          <dt>Home Assistant</dt><dd>#{ha_badge(status[:home_assistant])}</dd>
          <dt>Installation</dt><dd>#{if status.site_id, do: "linked", else: "not linked yet"}</dd>
          <dt>Configuration</dt><dd>#{version(status.config_version)}</dd>
          <dt>Plan</dt><dd>#{version(status.plan_version)}#{until(status.plan_expires_at)}</dd>
          <dt>Telemetry</dt><dd>#{telemetry(status)}</dd>
          <dt>Control</dt><dd>#{escape(status.control)}#{control_detail(status)}</dd>
          #{car_row(status)}<dt>Box</dt><dd>#{escape(status.hardware_id || "–")}</dd>
          <dt>Agent</dt><dd>#{escape(OpgewektAgent.version())}</dd>
        </dl>
      </div>
      #{readings_card(readings)}
      <p class="muted">Refreshes every 10 seconds.</p>
    </main>
    </body>
    </html>
    """
  end

  defp claim_card(%{site_id: nil, claim: %{"code" => code} = claim}) do
    """
    <div class="card">
      <p>Enter this claim code on the installation's page in the Opgewekt portal:</p>
      <div class="code">#{escape(code)}</div>
      <p class="muted">Valid until #{escape(claim["expires_at"])}; a new one appears automatically.</p>
    </div>
    """
  end

  defp claim_card(_status), do: ""

  # Set by hand as Home Assistant's hostname, which Tailscale uses as the
  # machine name
  defp name_card(%{name: name}) when is_binary(name) do
    """
    <div class="card">
      <dl>
        <dt>Box name</dt><dd><span class="name">#{escape(name)}</span></dd>
      </dl>
      <p class="muted">Use this as the Home Assistant hostname (Settings → System → Network) before connecting Tailscale.</p>
    </div>
    """
  end

  defp name_card(_status), do: ""

  defp problem_card(%{problem: nil}), do: ""

  defp problem_card(%{problem: problem}),
    do: ~s(<div class="card"><span class="badge bad">Problem</span> #{escape(problem)}</div>)

  defp connection_badge(:connected), do: ~s(<span class="badge ok">connected</span>)
  defp connection_badge(:not_configured), do: ~s(<span class="badge wait">not configured</span>)
  defp connection_badge(:registering), do: ~s(<span class="badge wait">registering</span>)
  defp connection_badge(:starting), do: ~s(<span class="badge wait">starting</span>)
  defp connection_badge(_other), do: ~s(<span class="badge bad">disconnected</span>)

  defp ha_badge(:connected), do: ~s(<span class="badge ok">connected</span>)
  defp ha_badge(:unauthorized), do: ~s(<span class="badge bad">token refused</span>)
  defp ha_badge(:not_configured), do: ~s(<span class="badge wait">not configured</span>)
  defp ha_badge(nil), do: ~s(<span class="badge wait">starting</span>)
  defp ha_badge(_other), do: ~s(<span class="badge bad">disconnected</span>)

  defp readings_card([]), do: ""

  defp readings_card(readings) do
    rows =
      Enum.map_join(readings, "", fn reading ->
        value =
          case reading.value do
            {:ok, value} -> "#{format_number(value)} #{unit(reading.role)}"
            :missing -> ~s(<span class="badge bad">missing</span>)
          end

        "<dt>#{escape(reading.asset)} · #{escape(reading.role)}</dt><dd>#{value}</dd>"
      end)

    ~s(<div class="card"><p><strong>Readings</strong></p><dl>#{rows}</dl></div>)
  end

  defp format_number(value) when abs(value) >= 100, do: value |> round() |> Integer.to_string()
  defp format_number(value), do: :erlang.float_to_binary(value * 1.0, decimals: 1)

  defp unit("power" <> _), do: "W"
  defp unit("energy" <> _), do: "Wh"
  defp unit("soc"), do: "%"
  defp unit("state_of_health"), do: "%"
  defp unit("current" <> _), do: "A"
  defp unit(_role), do: ""

  defp control_detail(%{battery_mode: mode} = status) when is_binary(mode) do
    edge = status[:edge_mode] |> to_string() |> String.replace("_", " ")

    quarter =
      if status[:quarter_limit_wh],
        do:
          " · this quarter hour #{status[:quarter_import_wh]} of #{status[:quarter_limit_wh]} Wh",
        else: ""

    " <span class=\"muted\">· #{escape(edge)} · battery #{escape(mode)} " <>
      "(#{escape(status[:battery_reason])})#{escape(quarter)}</span>"
  end

  defp control_detail(_status), do: ""

  defp car_row(%{ev: ev}) when is_binary(ev), do: "<dt>Car</dt><dd>#{escape(ev)}</dd>\n          "
  defp car_row(_status), do: ""

  defp telemetry(status) do
    waiting = status[:telemetry_waiting] || 0

    sent =
      if at = status[:telemetry_sent_at],
        do: "last sent #{Calendar.strftime(at, "%H:%M:%S")} UTC",
        else: "nothing sent yet"

    "#{waiting} #{if waiting == 1, do: "sample", else: "samples"} waiting · #{sent}"
  end

  defp version(nil), do: "–"
  defp version(version), do: "v#{version}"

  defp until(nil), do: ""
  defp until(at), do: ~s( <span class="muted">until #{escape(at)}</span>)

  defp escape(nil), do: ""

  defp escape(value) do
    value
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
