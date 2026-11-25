import Config

# OPGEWEKT_DATA_DIR overrides the state directory (for running the release
# outside Home Assistant)
if dir = System.get_env("OPGEWEKT_DATA_DIR") do
  config :opgewekt_agent, data_dir: dir
end
