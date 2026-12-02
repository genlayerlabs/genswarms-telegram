defmodule Genswarms.Telegram.SenderAgentCardGuardTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  @slot "telegram_agent_0"
  @cid "tg:1:0"

  defmodule Effects do
    defdelegate before_send(payload), to: Genswarms.Telegram.DeliveryEffects.Noop
    defdelegate after_send(payload, result), to: Genswarms.Telegram.DeliveryEffects.Noop
    defdelegate delivery_failed(payload, reason), to: Genswarms.Telegram.DeliveryEffects.Noop
    defdelegate redact_outbound(text, meta), to: Genswarms.Telegram.DeliveryEffects.Noop
    defdelegate after_delivery(d, o, m), to: Genswarms.Telegram.DeliveryEffects.Noop
    def action_refused(from, meta, %{test: pid}), do: send(pid, {:refused, from, meta})
  end

  defp state(guard, extra \\ %{}) do
    {:ok, fake} = Fake.start_link()
    me = self()

    guard_fun = fn origin, card, sender_state ->
      send(me, {:guard, origin, card, is_map(sender_state)})
      guard.({origin, card})
    end

    state =
      Sender.new(
        Map.merge(
          %{
            token: "x",
            client: Fake,
            client_opts: [fake: fake],
            rate_per_sec: 1_000,
            send_sources: [:worker],
            delivery_effects: {Effects, %{test: me}},
            agent_card_guard: guard_fun
          },
          extra
        )
      )

    {fake, %{state | slots: %{@slot => @cid}}}
  end

  defp card(buttons) do
    %{
      "action" => "send_card",
      # the agent cannot choose the target: the bound conversation wins
      "conversation_id" => "tg:999:0",
      "card" => %{"blocks" => [%{"kind" => "paragraph", "text" => "hi"}]},
      "buttons" => buttons
    }
  end

  @ok [[%{"text" => "Ok", "callback_data" => "ok"}]]
  @forged [[%{"text" => "Wipe", "callback_data" => "admin:wipe"}]]

  # the guard sees {origin, card}; forged = an admin callback anywhere in either
  defp policy(seen),
    do: if(inspect(seen) =~ "admin:", do: {:reject, :forged_action}, else: :allow)

  defp assert_rejected(state, fake, msg) do
    before = Fake.calls(fake)
    {:reply, body, _} = Sender.handle_message(@slot, msg, state)
    assert body =~ "agent_card_rejected"
    assert Fake.calls(fake) == before
  end

  defp markups(fake), do: Enum.map(Fake.calls(fake), & &1.payload[:reply_markup])

  test "guard allows a valid agent card and sees origin, slot and bound conversation" do
    {fake, state} = state(&policy/1)

    {:noreply, _} = Sender.handle_message(@slot, card(@ok), state)

    assert_received {:guard, origin, %{"blocks" => _}, true}
    markup = [[%{text: "Ok", callback_data: "ok"}]]

    assert origin == %{
             action: "send_card",
             from: @slot,
             slot: @slot,
             conversation_id: @cid,
             reply_markup: markup
           }

    assert [%{method: :send_rich_message}] = Fake.calls(fake)
    assert markups(fake) == [%{inline_keyboard: markup}]
  end

  test "guard rejects a forged action card: no Bot API call, refusal audited" do
    {fake, state} = state(&policy/1)
    assert_rejected(state, fake, card(@forged))

    assert_received {:refused, @slot,
                     %{action: "send_card", reason: {:agent_card_rejected, :forged_action}}}
  end

  test "guard also covers edit_card and stream_card" do
    {fake, state} = state(&policy/1)
    forged = card(@forged)

    for action <- ["edit_card", "stream_card"] do
      msg = Map.merge(forged, %{"action" => action, "message_id" => 1, "draft_id" => 7})
      {:reply, body, _} = Sender.handle_message(@slot, msg, state)
      assert body =~ "agent_card_rejected"
    end

    assert Fake.calls(fake) == []
  end

  test "raw reply_markup on send_card is what the guard sees (no buttons)" do
    {fake, state} = state(&policy/1)
    msg = Map.put(card(nil), "reply_markup", %{"inline_keyboard" => @forged})
    assert_rejected(state, fake, msg)

    # reply_markup wins over benign buttons on send paths: the guard sees it
    assert_rejected(state, fake, Map.put(msg, "buttons", @ok))
    # a keyboard hidden in the card itself is seen too
    assert_rejected(state, fake, put_in(card(nil), ["card", "buttons"], @forged))
  end

  test "keyboards on non-card agent actions are guarded" do
    {fake, state} = state(&policy/1)
    # own message 1, so the edit actions pass authorization and reach the guard
    {:noreply, state} =
      Sender.handle_message(@slot, %{"action" => "reply", "text" => "hi"}, state)

    for {action, extra} <- [
          {"reply", %{"text" => "hi"}},
          {"send", %{"text" => "hi"}},
          {"send_location", %{"latitude" => 41.0, "longitude" => 2.0}},
          {"edit_message", %{"message_id" => 1, "text" => "hi"}},
          {"edit_reply_markup", %{"message_id" => 1}}
        ],
        field <- ["buttons", "reply_markup"] do
      msg = Map.merge(extra, %{"action" => action, field => @forged})
      assert_rejected(state, fake, msg)
      assert_received {:guard, %{action: ^action, reply_markup: [[_]]}, nil, true}
    end
  end

  test "allowed edit_reply_markup sends exactly the approved keyboard" do
    {fake, state} = state(&policy/1)

    {:noreply, state} =
      Sender.handle_message(@slot, %{"action" => "reply", "text" => "hi"}, state)

    msg = %{"action" => "edit_reply_markup", "message_id" => 1, "reply_markup" => @ok}
    {:noreply, _} = Sender.handle_message(@slot, msg, state)

    assert [nil, %{inline_keyboard: [[%{callback_data: "ok"}]]}] = markups(fake)
  end

  test "a raising, throwing, exiting or malformed guard fails closed" do
    for guard <- [
          fn _ -> raise "boom" end,
          fn _ -> throw(:boom) end,
          fn _ -> exit(:boom) end,
          fn _ -> :maybe end
        ] do
      {fake, state} = state(guard)
      assert_rejected(state, fake, card(nil))
    end

    {_fake, state} = state(fn _ -> throw(:boom) end)
    {:reply, _, _} = Sender.handle_message(@slot, card(nil), state)
    assert_received {:refused, _, %{reason: {:agent_card_rejected, :guard_failed}}}
  end

  def mfa_guard(_origin, _card, _state, pid), do: send(pid, :mfa_called) && :allow

  test "guard config: MFA accepted, wrong shape raises at boot" do
    {fake, state} = state(nil, %{agent_card_guard: {__MODULE__, :mfa_guard, [self()]}})
    {:noreply, _} = Sender.handle_message(@slot, card(@ok), state)
    assert_received :mfa_called
    assert [%{method: :send_rich_message}] = Fake.calls(fake)

    for bad <- [fn _ -> :allow end, :module, {__MODULE__, :mfa_guard}, "x"] do
      assert_raise ArgumentError, ~r/agent_card_guard/, fn ->
        Sender.new(%{agent_card_guard: bad})
      end
    end
  end

  test "plain text agent replies bypass the guard" do
    {fake, state} = state(fn _ -> {:reject, :never} end)

    {:noreply, state} =
      Sender.handle_message(@slot, %{"action" => "reply", "text" => "plain"}, state)

    stream = %{"action" => "stream_text", "text" => "draft", "draft_id" => 7}
    {:noreply, _} = Sender.handle_message(@slot, stream, state)
    assert [%{method: :send_message}, %{method: :send_message_draft}] = Fake.calls(fake)

    {fake, state} = state(fn _ -> {:reject, :never} end)
    context = %{conversation_id: @cid, reply_to_message_id: nil}
    {:noreply, _} = Sender.handle_agent_reply(@slot, "native", context, state)
    assert [%{method: :send_message}] = Fake.calls(fake)

    refute_received {:guard, _, _, _}
  end

  test "trusted named emits are not blocked by the agent card guard" do
    {fake, state} = state(fn _ -> {:reject, :never} end, %{named_surface: [:cards]})

    trusted = Map.put(card(@forged), "conversation_id", @cid)

    {:noreply, _} = Sender.handle_message(:worker, trusted, state)
    {:noreply, _} = Sender.handle_message(:internal, trusted, state)

    refute_received {:guard, _, _, _}
    assert [%{method: :send_rich_message}, %{method: :send_rich_message}] = Fake.calls(fake)
  end

  test "no guard configured keeps existing behaviour" do
    {fake, state} = state(fn _ -> :allow end, %{agent_card_guard: nil})
    {:noreply, _} = Sender.handle_message(@slot, card(nil), state)
    assert [%{method: :send_rich_message}] = Fake.calls(fake)
  end

  test "operator-granted slot: origin reports the conversation actually delivered to" do
    {fake, state} = state(&policy/1, %{action_grants: %{message_ops: [@slot]}})

    msg = %{
      "action" => "copy_message",
      "conversation_id" => "tg:5:0",
      "from_chat_id" => "@source",
      "message_id" => 1,
      "reply_markup" => @ok
    }

    {:noreply, _} = Sender.handle_message(@slot, msg, state)
    assert_received {:guard, %{conversation_id: "tg:5:0"}, nil, true}
    assert [%{method: :copy_message, payload: %{chat_id: "5"}}] = Fake.calls(fake)
  end

  test "send_batch refuses agent-like or bound sources even if listed" do
    batch = %{
      "action" => "send_batch",
      "recipients" => ["tg:7:0"],
      "text" => "x",
      "buttons" => @forged
    }

    for {source, slots} <- [
          {@slot, %{@slot => @cid}},
          {"telegram_agent_9", %{}},
          {"helper", %{"helper" => @cid}}
        ] do
      {fake, state} = state(&policy/1, %{batch_sources: [source]})
      {:reply, body, _} = Sender.handle_message(source, batch, %{state | slots: slots})
      assert body =~ ~r/unauthorized_batch|unbound_slot/
      assert Fake.calls(fake) == []
    end
  end
end
