defmodule OpgewektAgent.BackupTest do
  # The fake Supervisor is global (persistent_term); not async
  use ExUnit.Case, async: false

  alias OpgewektAgent.Backup

  @moduletag :tmp_dir

  # Plays the Supervisor: writes the backup's bytes when downloaded
  defmodule FakeSupervisor do
    @behaviour OpgewektAgent.Backup.Supervisor

    @impl true
    def create_full(name, password, exclude_database?) do
      send(owner(), {:created, name, password, exclude_database?})

      case :persistent_term.get({__MODULE__, :data}, nil) do
        nil -> {:error, {:supervisor, 400, "No space left"}}
        _data -> {:ok, "slug1"}
      end
    end

    @impl true
    def download("slug1", path), do: File.write(path, :persistent_term.get({__MODULE__, :data}))

    @impl true
    def delete(slug) do
      send(owner(), {:deleted, slug})
      :ok
    end

    defp owner, do: :persistent_term.get({__MODULE__, :owner})
  end

  # Plays the platform's upload API, keeping what arrived in an Agent
  defp platform(fail_first? \\ false) do
    {:ok, store} =
      Agent.start_link(fn -> %{data: "", failed?: not fail_first?, complete: nil} end)

    request = fn method, url, headers, body, _opts ->
      assert {"authorization", "Bearer box-token"} in headers

      Agent.get_and_update(store, fn state ->
        cond do
          not state.failed? ->
            {{:error, :econnreset}, %{state | failed?: true}}

          method == :get ->
            {ok(%{status: "running", offset: byte_size(state.data)}), state}

          method == :put ->
            {"content-range", range} = List.keyfind(headers, "content-range", 0)
            [_, first, _last, _total] = Regex.run(~r/bytes (\d+)-(\d+)\/(\d+)/, range)
            {_type, part} = body

            if String.to_integer(first) == byte_size(state.data) do
              data = state.data <> part
              {ok(%{offset: byte_size(data)}), %{state | data: data}}
            else
              {{:ok, 409, [],
                JSON.encode!(%{error: "offset_mismatch", offset: byte_size(state.data)})}, state}
            end

          method == :post and String.ends_with?(url, "/complete") ->
            {_type, json} = body
            {ok(%{status: "stored"}), %{state | complete: JSON.decode!(json)}}
        end
      end)
    end

    {store, request}
  end

  defp ok(map), do: {:ok, 200, [], JSON.encode!(map)}

  setup %{tmp_dir: dir} do
    :persistent_term.put({FakeSupervisor, :owner}, self())

    run = %{
      "backup_id" => "b1",
      "password" => "ABCD-EFGH",
      "name" => "Opgewekt",
      "part_bytes" => 1_000,
      "max_bytes" => 100_000
    }

    %{run: run, dir: dir}
  end

  defp opts(dir, request),
    do: [
      platform_url: "https://app.example",
      token: "box-token",
      data_dir: dir,
      ha_version: "2026.11.1",
      supervisor: FakeSupervisor,
      request: request,
      retry_ms: [0, 0, 0]
    ]

  test "makes the backup, uploads it in parts and cleans up", %{run: run, dir: dir} do
    data = :crypto.strong_rand_bytes(2_500)
    :persistent_term.put({FakeSupervisor, :data}, data)
    File.write!(Path.join(dir, "backup-old.tar"), "left over")
    {store, request} = platform(true)

    assert :ok = Backup.run(run, opts(dir, request))

    assert_received {:created, "Opgewekt", "ABCD-EFGH", true}
    assert_received {:deleted, "slug1"}
    assert %{data: ^data, complete: complete} = Agent.get(store, & &1)
    assert complete["size"] == 2_500
    assert complete["sha256"] == :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    assert complete["slug"] == "slug1" and complete["ha_version"] == "2026.11.1"
    assert Path.wildcard(Path.join(dir, "backup-*.tar")) == []
  end

  test "reports the Supervisor's refusal", %{run: run, dir: dir} do
    :persistent_term.put({FakeSupervisor, :data}, nil)
    {_store, request} = platform()
    assert {:error, "supervisor: 400 No space left"} = Backup.run(run, opts(dir, request))
  end

  test "refuses a backup larger than the platform takes", %{run: run, dir: dir} do
    :persistent_term.put({FakeSupervisor, :data}, :binary.copy("a", 2_000))
    {_store, request} = platform()
    assert {:error, "too_large"} = Backup.run(%{run | "max_bytes" => 1_000}, opts(dir, request))
    assert_received {:deleted, "slug1"}
  end

  test "gives up when the platform stays unreachable", %{run: run, dir: dir} do
    :persistent_term.put({FakeSupervisor, :data}, "data")
    request = fn _method, _url, _headers, _body, _opts -> {:error, :nxdomain} end
    assert {:error, "upload: :nxdomain"} = Backup.run(run, opts(dir, request))
  end
end
