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

  defp parents(state),
    do: Enum.map(sends(state), &get_in(&1.payload, [:reply_parameters, :message_id]))

  test "overlapping turns queue: replies thread to 1 then 2, third is suppressed", %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> reply("a")
      |> reply("b")
      |> reply("c")

    assert ["b", "a"] = Enum.map(sends(s), & &1.payload.text)
    assert [2, 1] = parents(s)
    assert [%{result: {:error, :turn_spent}} | _] = s.sent
  end

  test "a turn without a parent enqueues an unthreaded allowance", %{state: s} do
    s = s |> turn(%{"reply_to_message_id" => 1}) |> turn() |> reply("a") |> reply("b")

    assert [nil, 1] = parents(s)
  end

  test "a turn for another conversation drops stale queued parents", %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> turn(%{"conversation_id" => @other, "reply_to_message_id" => 3})
      |> reply("a")
      |> reply("b")

    assert [%{conversation_id: @other, payload: %{reply_parameters: %{message_id: 3}}}] =
             sends(s)
  end

  test "the per-slot turn queue is bounded, dropping the oldest", %{state: s} do
    s = Enum.reduce(1..25, s, &turn(&2, %{"reply_to_message_id" => &1}))

    assert %{queue: queue} = s.turns[to_string(@slot)]
    assert queue == Enum.to_list(6..25)
  end

  test "bind_session after a turn removes the clamp", %{state: s} do
    s =
      s
      |> turn()
      |> reply("one")
      |> control(%{
        "action" => "bind_session",
        "slot" => to_string(@slot),
        "conversation_id" => @cid
      })
      |> reply("two")
      |> reply("three")

    refute Enum.any?(s.sent, &match?(%{result: {:error, :turn_spent}}, &1))
    refute_received {:suppressed, _, %{origin: :turn_clamp}}
  end

  test "a turn flushes the previous turn's held tail first", %{state: s} do
    s =
      s
      |> control(%{
        "action" => "bind_session",
        "slot" => to_string(@slot),
        "conversation_id" => @cid
      })
      |> reply("one")
      |> reply("tail")

    assert Map.has_key?(s.held, @cid)
    s = s |> turn() |> reply("answer")

    assert s.held == %{}
    assert ["answer", "tail", "one"] = Enum.map(sends(s), & &1.payload.text)
  end

  test "typing and turn for the same message owe one reply in either order", %{state: s} do
    typing = %{"action" => "typing", "conversation_id" => @cid, "message_id" => 5}

    a = s |> control(typing) |> turn(%{"reply_to_message_id" => 5})
    b = s |> turn(%{"reply_to_message_id" => 5}) |> control(typing)

    assert a.owed[@cid] == 1
    assert b.owed[@cid] == 1

    assert (s
            |> turn(%{"reply_to_message_id" => 6})
            |> turn(%{"reply_to_message_id" => 7})).owed[@cid] == 2
  end
end
