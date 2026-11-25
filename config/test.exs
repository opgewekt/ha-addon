import Config

# Every test that touches the store gets its own directory, see
# OpgewektAgent.StoreTest; the application itself starts on this one
config :opgewekt_agent, data_dir: Path.expand("../tmp/test_data", __DIR__)

config :logger, level: :warning
