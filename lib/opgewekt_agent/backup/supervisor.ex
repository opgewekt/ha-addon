defmodule OpgewektAgent.Backup.Supervisor do
  @moduledoc "What `OpgewektAgent.Backup` needs from Home Assistant's Supervisor (replaced in tests)."

  @callback create_full(
              name :: String.t(),
              password :: String.t(),
              exclude_database? :: boolean()
            ) ::
              {:ok, slug :: String.t()} | {:error, term()}
  @callback download(slug :: String.t(), path :: Path.t()) :: :ok | {:error, term()}
  @callback delete(slug :: String.t()) :: :ok | {:error, term()}
end
