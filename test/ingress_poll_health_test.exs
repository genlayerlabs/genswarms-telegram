defmodule Genswarms.Telegram.Objects.IngressPollHealthTest do
  @moduledoc "Issue #10: the `status` action is a poll health snapshot."
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Ingress

  setup do
    {:ok, fake} = Fake.start_link()
    {:ok, state} = Ingress.init(%{bot_token: "token", client: Fake, client_opts: [fake: fake]})
    {:ok, state: state}
  end

  defp status(state) do
    {:reply, json, _} = Ingress.handle_message(:test, ~s({"action":"status"}), state)
    Jason.decode!(json)
  end

  defp poll_result(state, result) do
    {{:noreply, state}, _log} =
      with_log(fn -> Ingress.handle_info({:telegram_poll_result, result}, state) end)

    state
  end

  test "disabled polling is reported explicitly, not as unhealthy", %{state: state} do
    assert %{
             "ok" => true,
             "poll_enabled" => false,
             "last_poll_ok_ms" => nil,
             "last_error" => nil,
             "poll_failures" => 0
           } = status(state)
  end

  test "Telegram error records last_error; success clears it", %{state: state} do
    state = poll_result(state, {:error, {:failed, 500, "Internal Server Error"}})
    s = status(state)
    assert s["poll_failures"] == 1
    assert s["last_error"] =~ "500"
    assert s["last_poll_ok_ms"] == nil

    s = state |> poll_result({:ok, [], 1}) |> status()
    assert s["poll_failures"] == 0
    assert s["last_error"] == nil
    assert is_integer(s["last_poll_ok_ms"])
  end

  test "poll task crash records last_error", %{state: state} do
    ref = make_ref()
    state = %{state | poll_ref: ref, poll_pid: self()}

    {{:noreply, state}, _log} =
      with_log(fn -> Ingress.handle_info({:DOWN, ref, :process, self(), :boom}, state) end)

    s = status(state)
    assert s["poll_failures"] == 1
    assert s["last_error"] =~ "boom"
  end
end

defmodule Genswarms.Telegram.Objects.IngressPollHealthRedactionTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Genswarms.Telegram.Objects.Ingress

  @token "123456:SECRET-poll-health-token"

  defmodule CrashClient do
    # function_clause on purpose: the crash reason carries the call args (token)
    def request(:never, _payload, _opts), do: :ok
  end

  defmodule LeakyErrorClient do
    def request(_method, _payload, opts), do: {:error, {:bad, opts}}
  end

  defp poll_once(client) do
    {:ok, state} = Ingress.init(%{bot_token: @token, client: client})
    {:noreply, state} = Ingress.handle_info(:poll, state)
    ref = state.poll_ref

    msg =
      receive do
        {:telegram_poll_result, _} = m -> m
        {:DOWN, ^ref, :process, _, _} = m -> m
      after
        5_000 -> flunk("no poll outcome")
      end

    {{:noreply, state}, _log} = with_log(fn -> Ingress.handle_info(msg, state) end)
    {:reply, json, _} = Ingress.handle_message(:test, ~s({"action":"status"}), state)
    json
  end

  test "a crashing poll task never leaks the token into status" do
    capture_log(fn ->
      json = poll_once(CrashClient)
      assert json =~ "last_error"
      assert Jason.decode!(json)["last_error"] =~ "[REDACTED]"
      refute json =~ @token
    end)
  end

  defmodule CrashStore do
    def read_offset(_bot_ref), do: raise("store down: #{"123456:SECRET-poll-health-token"}")
  end

  defmodule UpdateErrorStore do
    def read_offset(_bot_ref), do: 0
    def write_offset(_bot_ref, _offset), do: :ok
    def update_seen?(_bot_ref, _id), do: false
    def mark_update_seen(_bot_ref, _id), do: {:error, {:disk, "123456:SECRET-poll-health-token"}}
  end

  defp status_after(result, config) do
    {:ok, state} = Ingress.init(Map.merge(%{bot_token: @token}, config))

    {{:noreply, state}, _log} =
      with_log(fn -> Ingress.handle_info({:telegram_poll_result, result}, state) end)

    {:reply, json, _} = Ingress.handle_message(:test, ~s({"action":"status"}), state)
    json
  end

  test "a crash while handling the poll result never leaks the token" do
    json = status_after({:ok, [], 1}, %{store: CrashStore})
    assert Jason.decode!(json)["last_error"] =~ "[REDACTED]"
    refute json =~ @token
  end

  test "an {:error, reason} from an update never leaks the token" do
    json = status_after({:ok, [%{"update_id" => 1}], 2}, %{store: UpdateErrorStore})
    assert Jason.decode!(json)["last_error"] =~ "[REDACTED]"
    refute json =~ @token
  end

  test "last_error is capped at 500 chars" do
    json = status_after({:error, String.duplicate("x", 5_000)}, %{})
    last_error = Jason.decode!(json)["last_error"]
    assert String.length(last_error) == 500
  end

  test "a poll error carrying the token never leaks it into status" do
    json = poll_once(LeakyErrorClient)
    assert Jason.decode!(json)["last_error"] =~ "[REDACTED]"
    refute json =~ @token
  end
end
