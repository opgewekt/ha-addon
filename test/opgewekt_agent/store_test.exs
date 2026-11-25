defmodule OpgewektAgent.StoreTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.Store

  @moduletag :tmp_dir

  defp start(dir), do: start_supervised!({Store, data_dir: dir, name: nil}, id: make_ref())

  test "keeps values across restarts", %{tmp_dir: dir} do
    store = start(dir)
    assert Store.get(store, :credentials) == nil

    :ok = Store.put(store, :credentials, %{box_id: "b1", token: "t"})
    assert Store.get(store, :credentials) == %{"box_id" => "b1", "token" => "t"}

    # A new process reads it back from disk
    again = start(dir)
    assert Store.get(again, :credentials) == %{"box_id" => "b1", "token" => "t"}
  end

  test "nil deletes a value", %{tmp_dir: dir} do
    store = start(dir)
    :ok = Store.put(store, :plan, %{"version" => 3})
    :ok = Store.put(store, :plan, nil)
    assert Store.get(store, :plan) == nil
    refute File.exists?(Path.join([dir, "state", "plan.json"]))
  end

  test "writes atomically and leaves no temporary files", %{tmp_dir: dir} do
    store = start(dir)
    :ok = Store.put(store, :config, %{"version" => 1})
    :ok = Store.put(store, :config, %{"version" => 2})

    assert File.ls!(Path.join(dir, "state")) == ["config.json"]
  end

  test "ignores an unreadable file instead of crashing", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "state"))
    File.write!(Path.join([dir, "state", "plan.json"]), "{half a fi")

    ExUnit.CaptureLog.capture_log(fn ->
      store = start(dir)
      assert Store.get(store, :plan) == nil
    end)
  end

  test "refuses values that aren't JSON", %{tmp_dir: dir} do
    store = start(dir)
    assert {:error, _} = Store.put(store, :events, %{pid: self()})
  end
end
