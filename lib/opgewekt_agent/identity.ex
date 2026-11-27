defmodule OpgewektAgent.Identity do
  @moduledoc """
  The box's hardware id: stable for the life of the box, so registering
  again after a reinstall or a release is recognised as the same box.

  Taken from the Raspberry Pi's serial number when the add-on can read it
  (`pi-<serial>`), else a random id (`box-<random>`). Either way it is
  stored, so it never changes afterwards.
  """

  @serial_files [
    "/proc/device-tree/serial-number",
    "/sys/firmware/devicetree/base/serial-number"
  ]

  @doc "The stored hardware id, or a new one that is stored at once."
  @spec hardware_id(GenServer.server(), [Path.t()]) :: String.t()
  def hardware_id(store \\ OpgewektAgent.Store, serial_files \\ @serial_files) do
    case OpgewektAgent.Store.get(store, :identity) do
      %{"hardware_id" => id} when is_binary(id) ->
        id

      _ ->
        id = derive(serial_files)
        :ok = OpgewektAgent.Store.put(store, :identity, %{"hardware_id" => id})
        id
    end
  end

  @doc false
  def derive(serial_files) do
    case Enum.find_value(serial_files, &read_serial/1) do
      nil -> "box-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      serial -> "pi-" <> serial
    end
  end

  defp read_serial(path) do
    with {:ok, content} <- File.read(path),
         serial = content |> String.trim(<<0>>) |> String.trim() |> String.downcase(),
         true <- Regex.match?(~r/^[0-9a-f]{8,32}$/, serial) do
      serial
    else
      _ -> nil
    end
  end
end
