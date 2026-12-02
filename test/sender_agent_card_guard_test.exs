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
      guard.(card)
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

  defp forged?(card), do: inspect(card) =~ "admin:"
  defp policy(card), do: if(forged?(card), do: {:reject, :forged_action}, else: :allow)

  test "guard allows a valid agent card and sees origin, slot and bound conversation" do
    {fake, state} = state(&policy/1)

    {:noreply, _} =
      Sender.handle_message(@slot, card([[%{"text" => "Ok", "data" => "ok"}]]), state)

    assert_received {:guard, origin, %{"blocks" => _, "buttons" => [[_]]}, true}
    assert origin == %{action: "send_card", from: @slot, slot: @slot, conversation_id: @cid}
    assert [%{method: :send_rich_message}] = Fake.calls(fake)
  end

  test "guard rejects a forged action card: no Bot API call, refusal audited" do
    {fake, state} = state(&policy/1)
    forged = card([[%{"text" => "Wipe", "data" => "admin:wipe"}]])

    {:reply, body, _} = Sender.handle_message(@slot, forged, state)

    assert body =~ "agent_card_rejected"
    assert Fake.calls(fake) == []

    assert_received {:refused, @slot,
                     %{action: "send_card", reason: {:agent_card_rejected, :forged_action}}}
  end

  test "guard also covers edit_card and stream_card" do
    {fake, state} = state(&policy/1)
    forged = card([[%{"text" => "Wipe", "data" => "admin:wipe"}]])

    for action <- ["edit_card", "stream_card"] do
      msg = Map.merge(forged, %{"action" => action, "message_id" => 1, "draft_id" => 7})
      {:reply, body, _} = Sender.handle_message(@slot, msg, state)
      assert body =~ "agent_card_rejected"
    end

    assert Fake.calls(fake) == []
  end

  test "a raising or malformed guard fails closed" do
    for guard <- [fn _ -> raise "boom" end, fn _ -> :maybe end] do
      {fake, state} = state(guard)
      {:reply, body, _} = Sender.handle_message(@slot, card(nil), state)
      assert body =~ "agent_card_rejected"
      assert Fake.calls(fake) == []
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

    trusted =
      Map.put(card([[%{"text" => "Run", "data" => "admin:run"}]]), "conversation_id", @cid)

    {:noreply, _} = Sender.handle_message(:worker, trusted, state)

    refute_received {:guard, _, _, _}
    assert [%{method: :send_rich_message}] = Fake.calls(fake)
  end

  test "no guard configured keeps existing behaviour" do
    {fake, state} = state(fn _ -> :allow end, %{agent_card_guard: nil})
    {:noreply, _} = Sender.handle_message(@slot, card(nil), state)
    assert [%{method: :send_rich_message}] = Fake.calls(fake)
  end
end
