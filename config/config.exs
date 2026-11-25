import Config

# Where the add-on keeps its state. Home Assistant mounts /data for every
# add-on; it survives restarts and updates. Tests use a temporary directory.
config :opgewekt_agent, data_dir: "/data"

config :logger, :default_formatter, format: "$time [$level] $message\n"

import_config "#{config_env()}.exs"
