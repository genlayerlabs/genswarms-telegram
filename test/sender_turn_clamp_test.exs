defmodule Genswarms.Telegram.SenderTurnClampTest do
  @moduledoc """
  Turn-scoped one-reply clamp: a `turn` control message from the binding
  authority binds the slot and arms exactly one agent reply.
  """
  use ExUnit.Case, async: true

  alias Genswarms.Telegram.Objects.Sender

  @slot :telegram_agent_0
  @cid "tg:55:0"
  @other "tg:66:0"

  defmodule Effects do
    def before_send(_payload), do: :ok
    def after_send(_payload, _result), do: :ok
    def delivery_failed(_payload, _reason), do: :ok
    def redact_outbound(text, _meta), do: text

    def reply_suppressed(cid, meta, %{test_pid: pid}) do
      send(pid, {:suppressed, cid, meta})
      :ok
    end
  end

  setup do
    state =
      Sender.new(%{dry_run: true, delivery_effects: {Effects, %{test_pid: self()}}})

    %{state: state}
  end

  defp control(state, msg) do
    {:noreply, state} = Sender.handle_message(:telegram_ingress, msg, state)
    state
  end

  defp turn(state, extra \\ %{}) do
    control(
      state,
      Map.merge(
        %{"action" => "turn", "slot" => to_string(@slot), "conversation_id" => @cid},
        extra
      )
    )
  end

  defp reply(state, text, extra \\ %{}) do
    {:noreply, state} =
      Sender.handle_message(
        @slot,
        Map.merge(%{"action" => "reply", "text" => text}, extra),
        state
      )

    state
  end

  defp sends(state), do: Enum.filter(state.sent, &is_map(&1.payload))

  test "first reply after turn goes to the bound conversation, not the payload's", %{state: s} do
    s = s |> turn() |> reply("hi", %{"conversation_id" => @other})

    assert [%{conversation_id: @cid, payload: %{chat_id: "55", text: "hi"}}] = sends(s)
  end

  test "second reply without a new turn produces no Telegram send", %{state: s} do
    s = s |> turn() |> reply("one") |> reply("two")

    assert [%{payload: %{text: "one"}}] = sends(s)
    assert s.held == %{}
    assert [%{result: {:error, :turn_spent}} | _] = s.sent
    assert_received {:suppressed, @cid, %{origin: :turn_clamp, from: @slot}}
  end

  test "a new turn re-arms exactly one reply", %{state: s} do
    s = s |> turn() |> reply("one") |> turn() |> reply("two") |> reply("three")

    assert ["two", "one"] = Enum.map(sends(s), & &1.payload.text)
  end

  test "turn threads the reply to the turn's message when the reply has no parent", %{state: s} do
    s = s |> turn(%{"reply_to_message_id" => 42}) |> reply("hi")

    assert [%{payload: %{reply_parameters: %{message_id: 42}}}] = sends(s)
  end

  test "host-issued completions are clamped too", %{state: s} do
    ctx = %{conversation_id: @cid, reply_to_message_id: nil}
    s = turn(s)
    {:noreply, s} = Sender.handle_agent_reply(@slot, "one", ctx, s)
    {:noreply, s} = Sender.handle_agent_reply(@slot, "two", ctx, s)

    assert [%{payload: %{text: "one"}}] = sends(s)
  end

  test "unbind_session clears the binding and the allowance; unbound slots fail closed", %{
    state: s
  } do
    s = s |> turn() |> control(%{"action" => "unbind_session", "slot" => to_string(@slot)})

    assert s.slots == %{}
    assert s.turns == %{}

    assert {:reply, body, s} =
             Sender.handle_message(@slot, %{"action" => "reply", "text" => "x"}, s)

    assert Jason.decode!(body)["error"] == ":unbound_slot"
    assert sends(s) == []
  end

  test "only the binding authority may open a turn", %{state: s} do
    msg = %{"action" => "turn", "slot" => to_string(@slot), "conversation_id" => @cid}
    assert {:reply, body, s} = Sender.handle_message(:someone, msg, s)
    assert Jason.decode!(body)["error"] == ":unauthorized_binding"
    assert s.slots == %{}
  end

  test "bind_session keeps multi-reply behaviour", %{state: s} do
    s =
      control(s, %{
        "action" => "bind_session",
        "slot" => to_string(@slot),
        "conversation_id" => @cid
      })

    s = s |> reply("one") |> reply("two")
    # the second reply is held by the existing spam window, not dropped
    assert [%{payload: %{text: "one"}}] = sends(s)
    assert Map.has_key?(s.held, @cid)
  end
end
