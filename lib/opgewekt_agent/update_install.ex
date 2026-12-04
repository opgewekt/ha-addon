defmodule OpgewektAgent.UpdateInstall do
  @moduledoc """
  Installs an update for the platform (`update_install` in the box
  protocol): calls Home Assistant's `update.install` on the entity, with a
  backup first when the platform asks for one and the entity supports it.

  The result is what the box answers (`update_install_result`):

    * `:installed` - Home Assistant's call returned, or the entity already
      runs the version the platform asked for (the add-on updated itself
      and was restarted, and the platform sent the install again);
    * `{:error, reason}` - Home Assistant refused or failed it, the entity
      doesn't exist or can't be installed;
    * `:unknown` - no answer: the call timed out (a long install) or the
      connection dropped (Home Assistant restarts during a Core update).
      The platform follows the update entity's state instead.

  Right after the add-on starts Home Assistant's states may not have
  arrived yet: it waits for them for up to a minute.
  """

  require Logger

  alias OpgewektAgent.HA

  # `supported_features` bits of an update entity
  @feature_install 1
  @feature_backup 8

  @wait_ms 60_000
  @poll_ms 2_000

  @type result :: :installed | {:error, String.t()} | :unknown

  @doc """
  Runs an install (`%{"entity_id", "version", "backup"}`). Options for
  tests: `:state_fun`, `:available_fun`, `:call_service` (4 arguments like
  `OpgewektAgent.HA.call_service/4`), `:wait_ms` and `:poll_ms`.
  """
  @spec run(map(), keyword()) :: result()
  def run(%{"entity_id" => entity_id} = install, opts \\ []) do
    state_fun = Keyword.get(opts, :state_fun, &HA.state/1)
    available_fun = Keyword.get(opts, :available_fun, &HA.available?/0)
    call_service = Keyword.get(opts, :call_service, &HA.call_service/4)

    if wait_for(available_fun, Keyword.get(opts, :wait_ms, @wait_ms), opts) do
      entity_id |> state_fun.() |> install(install, call_service)
    else
      {:error, "home_assistant_unavailable"}
    end
  end

  defp install(nil, _install, _call_service), do: {:error, "not_found"}

  defp install(%{"attributes" => attributes}, install, call_service) do
    features =
      if is_integer(attributes["supported_features"]),
        do: attributes["supported_features"],
        else: 0

    version = install["version"]

    cond do
      is_binary(version) and attributes["installed_version"] == version ->
        :installed

      Bitwise.band(features, @feature_install) == 0 ->
        {:error, "not_installable"}

      true ->
        data =
          if install["backup"] == true and Bitwise.band(features, @feature_backup) != 0,
            do: %{"backup" => true},
            else: %{}

        "update"
        |> call_service.("install", %{"entity_id" => install["entity_id"]}, data)
        |> result()
    end
  end

  defp install(_state, _install, _call_service), do: {:error, "not_found"}

  defp result(:ok), do: :installed
  defp result({:error, {_kind, _code, message}}) when is_binary(message), do: {:error, message}
  defp result({:error, :unavailable}), do: {:error, "home_assistant_unavailable"}

  defp result({:error, reason}) do
    Logger.info("Update install without an answer from Home Assistant: #{inspect(reason)}")
    :unknown
  end

  defp wait_for(available_fun, remaining_ms, opts) do
    cond do
      available_fun.() ->
        true

      remaining_ms <= 0 ->
        false

      true ->
        poll_ms = Keyword.get(opts, :poll_ms, @poll_ms)
        Process.sleep(poll_ms)
        wait_for(available_fun, remaining_ms - poll_ms, opts)
    end
  end
end
