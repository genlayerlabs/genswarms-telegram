defmodule Genswarms.Telegram.SenderTurnClampTest do
  @moduledoc """
  Turn-scoped one-reply clamp: a `turn` control message from the binding
  authority binds the slot and queues one reply allowance (FIFO, bounded,
  expiring), threaded to its message.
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
    def redact_outbound("REDACT-ALL", _meta), do: ""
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
    assert Enum.map(queue, &elem(&1, 0)) == Enum.to_list(6..25)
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

  defp boot(extra) do
    Sender.new(
      Map.merge(%{dry_run: true, delivery_effects: {Effects, %{test_pid: self()}}}, extra)
    )
  end

  defp agent_reply(state, text, parent) do
    ctx = %{conversation_id: @cid, reply_to_message_id: parent}
    {:noreply, state} = Sender.handle_agent_reply(@slot, text, ctx, state)
    state
  end

  defp spent?(state), do: Enum.any?(state.sent, &match?(%{result: {:error, :turn_spent}}, &1))

  test "a retried turn for the same message does not queue a second allowance", %{state: s} do
    s = s |> turn(%{"reply_to_message_id" => 5}) |> turn(%{"reply_to_message_id" => 5})

    assert s.owed[@cid] == 1
    s = s |> reply("a") |> reply("b")

    assert [5] = parents(s)
    assert spent?(s)
  end

  test "allowances older than turn_ttl_ms expire on the next turn" do
    s = boot(%{turn_ttl_ms: 1}) |> turn(%{"reply_to_message_id" => 1})
    Process.sleep(5)
    s = s |> turn(%{"reply_to_message_id" => 2}) |> reply("a") |> reply("b")

    assert [2] = parents(s)
    assert spent?(s)
  end

  test "allowances older than turn_ttl_ms expire when a reply arrives" do
    s = boot(%{turn_ttl_ms: 1}) |> turn(%{"reply_to_message_id" => 1})
    Process.sleep(5)
    s = reply(s, "late")

    assert sends(s) == []
    assert spent?(s)
  end

  test "turn_ttl_ms is validated at boot" do
    assert_raise ArgumentError, fn -> boot(%{turn_ttl_ms: 0}) end
    assert_raise ArgumentError, fn -> boot(%{turn_ttl_ms: "10m"}) end
  end

  test "a reply naming a queued parent consumes that entry, not the head", %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> reply("to two", %{"reply_to_message_id" => 2})
      |> reply("to one")

    assert [1, 2] = parents(s)
  end

  test "handle_agent_reply/4: a named parent consumes it, nil means not set", %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> agent_reply("to two", 2)
      |> agent_reply("to one", nil)

    assert [1, 2] = parents(s)
  end

  test "an empty or fully redacted reply does not consume the allowance", %{state: s} do
    s = s |> turn() |> reply("   ") |> reply("REDACT-ALL") |> reply("real answer")

    assert [%{payload: %{text: "real answer"}}] = sends(s)
    refute spent?(s)
  end

  test "a helper slot_reply never consumes the agent's allowance" do
    s = boot(%{slot_reply_sources: [:helper]}) |> turn()

    {:noreply, s} =
      Sender.handle_message(
        :helper,
        %{"action" => "slot_reply", "slot" => to_string(@slot), "content" => "working on it"},
        s
      )

    s = reply(s, "answer")

    assert "answer" in Enum.map(sends(s), & &1.payload.text)
    refute spent?(s)
  end

  test "claim A: a delayed completion for the old chat does not spend the new chat's allowance",
       %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"conversation_id" => @other, "reply_to_message_id" => 2})

    {:noreply, s} =
      Sender.handle_agent_reply(
        @slot,
        "late answer for A",
        %{conversation_id: @cid, reply_to_message_id: 1},
        s
      )

    s = reply(s, "answer for B")

    assert [
             %{conversation_id: @other, payload: %{text: "answer for B"}},
             %{conversation_id: @cid}
           ] =
             sends(s)

    refute spent?(s)
  end

  test "claim B: a parent still queued stays valid for threading past the inbound cache",
       %{state: s} do
    s = Enum.reduce(1..9, s, &turn(&2, %{"reply_to_message_id" => &1})) |> reply("to one")

    assert [1] = parents(s)
  end

  test "claim C: a reply naming an answered parent does not spend another message's allowance",
       %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> reply("to one", %{"reply_to_message_id" => 1})
      |> reply("to one again", %{"reply_to_message_id" => 1})
      |> reply("to two")

    assert [2, 1] = parents(s)
    assert spent?(s)
  end

  test "claim C: a named, unqueued parent may use an unthreaded allowance", %{state: s} do
    s = s |> turn() |> reply("hi", %{"reply_to_message_id" => 1})

    assert [%{payload: %{text: "hi"}}] = sends(s)
  end

  test "claim D: entries dropped by the bound or the TTL release their owed credit", %{state: s} do
    s = Enum.reduce(1..21, s, &turn(&2, %{"reply_to_message_id" => &1}))
    assert s.owed[@cid] == 20

    s = Enum.reduce(1..20, s, &reply(&2, "answer #{&1}"))
    refute Map.has_key?(s.owed, @cid)

    s = boot(%{turn_ttl_ms: 1}) |> turn(%{"reply_to_message_id" => 1})
    Process.sleep(5)
    s = turn(s, %{"reply_to_message_id" => 2})
    assert s.owed[@cid] == 1
  end

  test "a retried turn whose id aged out of the inbound cache owes nothing extra", %{state: s} do
    s = Enum.reduce(1..9, s, &turn(&2, %{"reply_to_message_id" => &1}))
    assert s.owed[@cid] == 9

    s = turn(s, %{"reply_to_message_id" => 1})
    assert s.owed[@cid] == 9
  end

  test "bug A: a turn for another chat releases the old chat's owed credits", %{state: s} do
    s =
      s
      |> turn(%{"reply_to_message_id" => 1})
      |> turn(%{"reply_to_message_id" => 2})
      |> turn(%{"conversation_id" => @other, "reply_to_message_id" => 3})

    refute Map.has_key?(s.owed, @cid)

    s = s |> turn(%{"reply_to_message_id" => 4}) |> reply("answer")
    refute Map.has_key?(s.owed, @cid)
    refute Map.has_key?(s.typing, @cid)
  end

  test "bug A: unbind_session and bind_session release the queue's owed credits", %{state: s} do
    unbind = %{"action" => "unbind_session", "slot" => to_string(@slot)}
    bind = %{"action" => "bind_session", "slot" => to_string(@slot), "conversation_id" => @other}

    for clear <- [unbind, bind] do
      cleared =
        s
        |> turn(%{"reply_to_message_id" => 1})
        |> turn(%{"reply_to_message_id" => 2})
        |> control(clear)

      refute Map.has_key?(cleared.owed, @cid)
    end
  end

  test "bug B: retrying an expired turn re-credits it, so the spam window cannot hold it" do
    s = boot(%{turn_ttl_ms: 20}) |> turn(%{"reply_to_message_id" => 1}) |> reply("a")
    s = turn(s, %{"reply_to_message_id" => 2})
    Process.sleep(30)
    s = s |> turn(%{"reply_to_message_id" => 2}) |> reply("b")

    assert ["b", "a"] = Enum.map(sends(s), & &1.payload.text)
    assert s.held == %{}
  end

  defp turn_credits(state, cid) do
    state.turns
    |> Map.values()
    |> Enum.filter(&(&1.cid == cid))
    |> Enum.map(&length(&1.queue))
    |> Enum.sum()
  end

  defp step(s, {:turn, cid, parent}),
    do: turn(s, %{"conversation_id" => cid, "reply_to_message_id" => parent})

  defp step(s, :expire) do
    Process.sleep(60)
    s
  end

  defp step(s, {:reply, parent}) do
    msg = %{"action" => "reply", "text" => "r#{System.unique_integer([:positive])}"}
    msg = if parent, do: Map.put(msg, "reply_to_message_id", parent), else: msg

    case Sender.handle_message(@slot, msg, s) do
      {:noreply, s} -> s
      {:reply, _body, s} -> s
    end
  end

  defp step(s, {:control, action}) do
    control(s, %{"action" => action, "slot" => to_string(@slot), "conversation_id" => @cid})
  end

  test "property: turn credits in owed always equal queued entries per chat" do
    :rand.seed(:exsss, {1, 2, 3})

    ops = fn ->
      case :rand.uniform(10) do
        n when n <= 3 -> {:turn, @cid, Enum.random([nil, 1, 2, 3, 4])}
        4 -> {:turn, @other, Enum.random([nil, 5, 6])}
        n when n <= 7 -> {:reply, Enum.random([nil, nil, 1, 2, 9])}
        8 -> :expire
        9 -> {:control, "unbind_session"}
        10 -> {:control, "bind_session"}
      end
    end

    for _run <- 1..40 do
      ops_list = for _ <- 1..12, do: ops.()

      final =
        Enum.reduce(ops_list, boot(%{turn_ttl_ms: 50}), fn op, s ->
          s = step(s, op)

          for cid <- [@cid, @other] do
            assert Map.get(s.owed, cid, 0) == turn_credits(s, cid),
                   "#{cid} after #{inspect(op)} in #{inspect(ops_list)}"
          end

          s
        end)

      final = step(final, {:control, "unbind_session"})
      assert final.turns == %{}
      assert final.owed == %{}
    end
  end

  defp typing(state, cid, id) do
    control(state, %{"action" => "typing", "conversation_id" => cid, "message_id" => id})
  end

  # feed a chat's typing ticks until the indicator stops
  defp run_typing_out(state, cid) do
    case Map.get(state.typing, cid) do
      nil ->
        state

      _ ->
        {:noreply, state} = Sender.handle_info({:typing, cid}, state)
        run_typing_out(state, cid)
    end
  end

  test "bug 1: nine typing-then-turn messages count each message once", %{state: s} do
    s = Enum.reduce(1..9, s, &typing(&2, @cid, &1))
    s = Enum.reduce(1..9, s, &turn(&2, %{"reply_to_message_id" => &1}))
    assert s.owed[@cid] == 9

    s = Enum.reduce(1..9, s, &reply(&2, "answer #{&1}"))
    refute Map.has_key?(s.owed, @cid)
    refute Map.has_key?(s.typing, @cid)
  end

  test "bug 1: nine turn-then-typing messages count each message once", %{state: s} do
    s = Enum.reduce(1..9, s, &turn(&2, %{"reply_to_message_id" => &1}))
    s = Enum.reduce(1..9, s, &typing(&2, @cid, &1))
    assert s.owed[@cid] == 9
  end

  test "bug 2: completed chats leave no credit bookkeeping behind", %{state: s} do
    s =
      Enum.reduce(1..128, s, fn i, s ->
        cid = "tg:#{1000 + i}:0"

        s
        |> typing(cid, 1)
        |> turn(%{"conversation_id" => cid, "reply_to_message_id" => 1})
        |> reply("answer")
        |> run_typing_out(cid)
      end)

    for key <- [:typed, :credited], do: assert(Map.get(s, key, %{}) == %{})
  end
end
