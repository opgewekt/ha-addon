defmodule OpgewektAgent.IdentityTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.{Identity, Store}

  @moduletag :tmp_dir

  test "uses the Pi's serial number and keeps the id", %{tmp_dir: dir} do
    serial = Path.join(dir, "serial-number")
    File.write!(serial, "10000000a1b2c3d4" <> <<0>>)
    store = start_supervised!({Store, data_dir: dir, name: nil})

    assert Identity.hardware_id(store, [serial]) == "pi-10000000a1b2c3d4"

    # Stored: a later change of the file doesn't change the id
    File.write!(serial, "ffffffffffffffff")
    assert Identity.hardware_id(store, [serial]) == "pi-10000000a1b2c3d4"
  end

  test "falls back to a random id when there's no serial number", %{tmp_dir: dir} do
    store = start_supervised!({Store, data_dir: dir, name: nil})
    id = Identity.hardware_id(store, [Path.join(dir, "missing")])

    assert id =~ ~r/^box-[0-9a-f]{12}$/
    assert Identity.hardware_id(store, []) == id
  end
end
