import Config

# OPGEWEKT_DATA_DIR overrides the state directory (for running the release
# outside Home Assistant)
if dir = System.get_env("OPGEWEKT_DATA_DIR") do
  config :opgewekt_agent, data_dir: dir
end

# Home Assistant's websocket API. In the add-on the Supervisor provides the
# token (`homeassistant_api: true` in addon/config.yaml). In development,
# HA_URL and HA_TOKEN point at a Home Assistant of your own.
supervisor_token = System.get_env("SUPERVISOR_TOKEN")
ha_url = System.get_env("HA_URL")
ha_token = System.get_env("HA_TOKEN")

# The Supervisor API, for backups (`hassio_api: true` in addon/config.yaml)
if supervisor_token do
  config :opgewekt_agent, :supervisor_api, url: "http://supervisor", token: supervisor_token
end

cond do
  supervisor_token ->
    config :opgewekt_agent, :home_assistant,
      url: "ws://supervisor/core/websocket",
      token: supervisor_token

  ha_url && ha_token && config_env() != :test ->
    ws_url =
      ha_url
      |> String.trim_trailing("/")
      |> String.replace_prefix("https://", "wss://")
      |> String.replace_prefix("http://", "ws://")

    config :opgewekt_agent, :home_assistant, url: ws_url <> "/api/websocket", token: ha_token

  true ->
    :ok
end
