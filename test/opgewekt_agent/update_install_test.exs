defmodule OpgewektAgent.UpdateInstallTest do
  use ExUnit.Case, async: true

  alias OpgewektAgent.UpdateInstall

  @install %{
    "install_id" => "i1",
    "entity_id" => "update.mosquitto_update",
    "version" => "6.5.2",
    "backup" => true
  }

  defp state(installed, features) do
    %{
      "state" => "on",
      "attributes" => %{
        "installed_version" => installed,
        "latest_version" => "6.5.2",
        "supported_features" => features
      }
    }
  end

  defp run(install \\ @install, state, call_result, opts \\ []) do
    test_pid = self()

    UpdateInstall.run(
      install,
      Keyword.merge(
        [
          state_fun: fn _entity_id -> state end,
          available_fun: fn -> true end,
          call_service: fn domain, service, target, data ->
            send(test_pid, {:call, domain, service, target, data})
            call_result
          end
        ],
        opts
      )
    )
  end

  test "calls update.install, with a backup when the entity supports one" do
    assert run(state("6.5.1", 9), :ok) == :installed

    assert_received {:call, "update", "install", %{"entity_id" => "update.mosquitto_update"},
                     %{"backup" => true}}

    assert run(state("6.5.1", 1), :ok) == :installed
    assert_received {:call, "update", "install", _, data} when data == %{}

    assert run(%{@install | "backup" => false}, state("6.5.1", 9), :ok) == :installed
    assert_received {:call, "update", "install", _, data} when data == %{}
  end

  test "reports Home Assistant's error, and nothing when it doesn't answer" do
    assert run(state("6.5.1", 1), {:error, {:service, "home_assistant_error", "No space left"}}) ==
             {:error, "No space left"}

    assert run(state("6.5.1", 1), {:error, :timeout}) == :unknown
    assert run(state("6.5.1", 1), {:error, :disconnected}) == :unknown

    assert run(state("6.5.1", 1), {:error, :unavailable}) ==
             {:error, "home_assistant_unavailable"}
  end

  test "doesn't call Home Assistant when it can't or needn't" do
    assert run(state("6.5.2", 1), :ok) == :installed
    assert run(state("6.5.1", 0), :ok) == {:error, "not_installable"}
    assert run(nil, :ok) == {:error, "not_found"}
    refute_received {:call, _, _, _, _}

    assert run(@install, state("6.5.1", 1), :ok,
             available_fun: fn -> false end,
             wait_ms: 2,
             poll_ms: 1
           ) ==
             {:error, "home_assistant_unavailable"}

    refute_received {:call, _, _, _, _}
  end
end
