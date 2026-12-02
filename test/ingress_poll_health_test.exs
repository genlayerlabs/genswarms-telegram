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
