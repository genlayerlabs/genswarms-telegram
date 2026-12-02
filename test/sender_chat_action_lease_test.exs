defmodule Genswarms.Telegram.SenderChatActionLeaseTest do
  use ExUnit.Case, async: true

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  @slot "telegram_agent_0"
  @cid "tg:55:0"

  defp boot(opts \\ []) do
    {:ok, fake} = Fake.start_link()

    {:ok, state} =
      Sender.init(
        Map.merge(
          %{
            bot_token: "test-token",
            client: Fake,
            client_opts: [fake: fake],
            binding_authority: :telegram_ingress,
            chat_action_sources: [:helper]
          },
          Map.new(opts)
        )
      )

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "bind_session", "slot" => @slot, "conversation_id" => @cid},
        state
      )

    {fake, state}
  end

  defp lease(from, state_name, state, extra \\ %{}) do
    Sender.handle_message(
      from,
      Map.merge(%{"action" => "chat_action", "slot" => @slot, "state" => state_name}, extra),
      state
    )
  end

  defp methods(fake), do: Enum.map(Fake.calls(fake), & &1.method)

  test "trusted helper starts typing for the bound slot's conversation and stops it" do
    {fake, state} = boot()

    {:noreply, state} = lease(:helper, "start", state)

    assert [%{method: :send_chat_action, payload: %{chat_id: "55", action: "typing"}}] =
             Fake.calls(fake)

    assert state.typing[@cid] == 15

    {:noreply, state} = lease(:helper, "stop", state)
    refute Map.has_key?(state.typing, @cid)

    # a stopped lease's pending tick is a no-op
    {:noreply, _state} = Sender.handle_info({:typing, @cid}, state)
    assert methods(fake) == [:send_chat_action]
  end

  test "helper cannot name the conversation" do
    {fake, state} = boot()

    assert {:reply, body, state} =
             lease(:helper, "start", state, %{"conversation_id" => "tg:9:0"})

    assert body =~ "conversation_not_allowed"
    assert Fake.calls(fake) == []
    assert state.typing == %{}
  end

  test "unbound slot is refused without calling Telegram" do
    {fake, state} = boot()

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "unbind_session", "slot" => @slot},
        state
      )

    assert {:reply, body, _state} = lease(:helper, "start", state)
    assert body =~ "unbound_slot"
    assert Fake.calls(fake) == []
  end

  test "unauthorized helpers and agents never call Telegram" do
    {fake, state} = boot()

    for from <- [:stranger, String.to_atom(@slot), :telegram_ingress] do
      assert {:reply, body, _} = lease(from, "start", state)
      assert body =~ "unauthorized"
    end

    assert Fake.calls(fake) == []
  end

  test "unbind stops an active lease" do
    {_fake, state} = boot()
    {:noreply, state} = lease(:helper, "start", state)

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "unbind_session", "slot" => @slot},
        state
      )

    refute Map.has_key?(state.typing, @cid)
  end

  test "reply stops an active lease" do
    {_fake, state} = boot()
    {:noreply, state} = lease(:helper, "start", state)

    {:noreply, state} =
      Sender.handle_message(
        String.to_atom(@slot),
        %{"action" => "reply", "text" => "done"},
        state
      )

    refute Map.has_key?(state.typing, @cid)
  end

  test "refresh is bounded by the max tick count" do
    {fake, state} = boot()
    {:noreply, state} = lease(:helper, "start", state)

    state =
      Enum.reduce(1..20, state, fn _, st ->
        {:noreply, st} = Sender.handle_info({:typing, @cid}, st)
        st
      end)

    refute Map.has_key?(state.typing, @cid)
    assert state.chat_leases == %{}
    # one immediate action + 14 refreshes, then the cap clears it
    assert length(methods(fake)) == 15
  end

  test "invalid state is refused" do
    {fake, state} = boot()
    assert {:reply, body, _} = lease(:helper, "pause", state)
    assert body =~ "invalid_chat_action"
    assert Fake.calls(fake) == []
  end

  test "an agent slot listed as a source still cannot drive another slot's typing" do
    {fake, state} = boot(chat_action_sources: [:telegram_agent_1, "telegram_agent_1"])

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{
          "action" => "bind_session",
          "slot" => "telegram_agent_1",
          "conversation_id" => "tg:77:0"
        },
        state
      )

    for from <- [:telegram_agent_1, "telegram_agent_1"] do
      assert {:reply, body, _} = lease(from, "start", state)
      assert body =~ "unauthorized"
    end

    assert Fake.calls(fake) == []
  end

  test "a non-string slot is refused instead of crashing" do
    {fake, state} = boot()

    for slot <- [%{"x" => 1}, [1], 7] do
      assert {:reply, body, _} = lease(:helper, "start", state, %{"slot" => slot})
      assert body =~ "invalid_chat_action"
    end

    assert Fake.calls(fake) == []
  end

  for action <- ["bind_session", "turn"] do
    test "#{action} to a different conversation stops the lease" do
      {_fake, state} = boot()
      {:noreply, state} = lease(:helper, "start", state)

      {:noreply, state} =
        Sender.handle_message(
          :telegram_ingress,
          %{"action" => unquote(action), "slot" => @slot, "conversation_id" => "tg:66:0"},
          state
        )

      refute Map.has_key?(state.typing, @cid)
      assert state.chat_leases == %{}
    end
  end

  test "re-binding to the same conversation keeps the lease" do
    {_fake, state} = boot()
    {:noreply, state} = lease(:helper, "start", state)

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "bind_session", "slot" => @slot, "conversation_id" => @cid},
        state
      )

    assert state.chat_leases == %{@slot => @cid}
    assert Map.has_key?(state.typing, @cid)
  end

  test "under a turn binding, helper stop cancels typing and no ticks follow" do
    {fake, state} = boot()

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "turn", "slot" => @slot, "conversation_id" => @cid},
        state
      )

    {:noreply, state} = lease(:helper, "start", state)
    {:noreply, state} = lease(:helper, "stop", state)
    refute Map.has_key?(state.typing, @cid)

    {:noreply, _state} = Sender.handle_info({:typing, @cid}, state)
    assert methods(fake) == [:send_chat_action]
  end

  test "helper stop does not cancel typing started by ingress" do
    {_fake, state} = boot()

    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "typing", "conversation_id" => @cid, "message_id" => 9},
        state
      )

    {:noreply, state} = lease(:helper, "start", state)
    {:noreply, state} = lease(:helper, "stop", state)
    assert Map.has_key?(state.typing, @cid)
  end

  defp bind(state, slot, cid) do
    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "bind_session", "slot" => slot, "conversation_id" => cid},
        state
      )

    state
  end

  test "a bound slot with a non-prefixed name cannot drive another slot's typing" do
    {fake, state} = boot(chat_action_sources: [:worker_0])
    state = bind(state, "worker_0", "tg:77:0")

    assert {:reply, body, _} = lease(:worker_0, "start", state)
    assert body =~ "unauthorized"
    assert Fake.calls(fake) == []
  end

  test "stopping one of two leases on a conversation keeps typing for the other" do
    {_fake, state} = boot()
    state = bind(state, "telegram_agent_1", @cid)

    {:noreply, state} = lease(:helper, "start", state)
    {:noreply, state} = lease(:helper, "start", state, %{"slot" => "telegram_agent_1"})
    {:noreply, state} = lease(:helper, "stop", state)
    assert Map.has_key?(state.typing, @cid)

    {:noreply, state} = lease(:helper, "stop", state, %{"slot" => "telegram_agent_1"})
    refute Map.has_key?(state.typing, @cid)
  end

  @tag timeout: 15_000
  test "a stale refresh timer from a stopped lease does not tick the new lease" do
    {fake, state} = boot()

    {:noreply, state} = lease(:helper, "start", state)
    {:noreply, state} = lease(:helper, "stop", state)
    {:noreply, state} = lease(:helper, "start", state)
    assert length(methods(fake)) == 2

    # both the old and the new 4s timers fire; only the live one may refresh
    state =
      Enum.reduce(1..2, state, fn _, st ->
        assert_receive {:typing, @cid, _} = tick, 5_000
        {:noreply, st} = Sender.handle_info(tick, st)
        st
      end)

    assert length(methods(fake)) == 3
    assert state.typing[@cid] == 14
  end

  @tag timeout: 15_000
  test "typing bookkeeping is empty after many chats finish via reply and final tick" do
    {_fake, state} = boot()
    chats = for i <- 1..20, do: {"slot_#{i}", "tg:#{1000 + i}:0"}

    # half via ingress typing, half via a helper lease
    state =
      Enum.reduce(chats, state, fn {slot, cid}, st ->
        st = bind(st, slot, cid)

        if rem(String.length(slot), 2) == 0 do
          {:noreply, st} =
            Sender.handle_message(
              :telegram_ingress,
              %{"action" => "typing", "conversation_id" => cid, "message_id" => 1},
              st
            )

          st
        else
          {:noreply, st} = lease(:helper, "start", st, %{"slot" => slot})
          st
        end
      end)

    state =
      Enum.reduce(chats, state, fn {slot, _cid}, st ->
        {:noreply, st} =
          Sender.handle_message(String.to_atom(slot), %{"action" => "reply", "text" => "ok"}, st)

        st
      end)

    state =
      Enum.reduce(chats, state, fn _, st ->
        assert_receive {:typing, _cid, _ref} = tick, 5_000
        {:noreply, st} = Sender.handle_info(tick, st)
        st
      end)

    assert state.typing == %{}
    assert state.typing_refs == %{}
    assert state.ingress_typing == MapSet.new()
    assert state.chat_leases == %{}
  end
end
