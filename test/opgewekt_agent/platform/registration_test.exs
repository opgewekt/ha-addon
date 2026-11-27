defmodule OpgewektAgent.Platform.RegistrationTest do
  # One fake platform (an :httpd server) for the whole module
  use ExUnit.Case, async: false

  alias OpgewektAgent.Platform.Registration

  defmodule FakePlatform do
    require Record
    Record.defrecordp(:mod, Record.extract(:mod, from_lib: "inets/include/httpd.hrl"))

    def unquote(:do)(mod_data) do
      request = %{
        method: to_string(mod(mod_data, :method)),
        uri: to_string(mod(mod_data, :request_uri)),
        headers:
          Map.new(mod(mod_data, :parsed_header), fn {k, v} -> {to_string(k), to_string(v)} end),
        body: to_string(mod(mod_data, :entity_body))
      }

      send(:persistent_term.get({__MODULE__, :test}), {:request, request})
      {status, headers, body} = :persistent_term.get({__MODULE__, :response})

      response_headers =
        [
          code: status,
          content_type: ~c"application/json",
          content_length: Integer.to_charlist(byte_size(body))
        ] ++
          headers

      {:proceed, [{:response, {:response, response_headers, [body]}}]}
    end
  end

  setup_all do
    # A free port: :httpd can't tell a stand-alone server's port afterwards
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)

    {:ok, pid} =
      :inets.start(
        :httpd,
        [
          port: port,
          server_name: ~c"fake",
          server_root: ~c"/tmp",
          document_root: ~c"/tmp",
          bind_address: {127, 0, 0, 1},
          modules: [FakePlatform]
        ],
        :stand_alone
      )

    on_exit(fn -> :inets.stop(:stand_alone, pid) end)
    %{url: "http://localhost:#{port}"}
  end

  setup do
    :persistent_term.put({FakePlatform, :test}, self())
    :ok
  end

  defp respond(status, body, headers \\ []),
    do: :persistent_term.put({FakePlatform, :response}, {status, headers, body})

  test "registers with the secret as bearer token", %{url: url} do
    respond(
      201,
      ~s({"box_id":"b1","token":"t1","claim_code":"ABCD-EFGH","claim_code_expires_at":"2099-01-01T00:00:00Z"})
    )

    assert {:ok, %{"box_id" => "b1", "token" => "t1", "claim_code" => "ABCD-EFGH"}} =
             Registration.register(url, "opw_secret", "pi-123")

    assert_received {:request, %{method: "POST", uri: "/api/boxes/register"} = request}
    assert request.headers["authorization"] == "Bearer opw_secret"
    assert %{"hardware_id" => "pi-123", "agent_version" => _} = JSON.decode!(request.body)
  end

  test "maps the platform's refusals", %{url: url} do
    respond(401, ~s({"error":"invalid_provisioning_secret"}))
    assert {:error, :invalid_secret} = Registration.register(url, "x", "pi-123")

    respond(409, ~s({"error":"already_claimed"}))
    assert {:error, :already_claimed} = Registration.register(url, "x", "pi-123")

    respond(409, ~s({"error":"other_installer"}))
    assert {:error, :other_installer} = Registration.register(url, "x", "pi-123")

    respond(422, ~s({"error":"invalid","errors":{"hardware_id":["is invalid"]}}))
    assert {:error, {:invalid, %{"hardware_id" => _}}} = Registration.register(url, "x", "pi-123")

    respond(429, ~s({"error":"rate_limited"}), [{~c"retry-after", ~c"120"}])
    assert {:error, {:rate_limited, 120}} = Registration.register(url, "x", "pi-123")

    respond(502, "")

    assert {:error, {:unavailable, {:http_status, 502}}} =
             Registration.register(url, "x", "pi-123")
  end

  test "an unreachable platform is unavailable" do
    assert {:error, {:unavailable, _}} =
             Registration.register("http://localhost:1", "x", "pi-123")
  end
end
