defmodule Genswarms.Telegram.SenderEmitActionTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Actions
  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  @cid "tg:42:0"
  @slot "telegram_agent_0"

  defmodule Effects do
    def before_send(_payload, _ctx), do: :ok
    def after_send(_payload, _response, _ctx), do: :ok
    def delivery_failed(_payload, _reason, _ctx), do: :ok
    def redact_outbound(text, _meta, _ctx), do: text

    def after_delivery(delivery, _outcome, meta, %{test_pid: pid}),
      do: send(pid, {:logical, delivery.conversation_id, meta})

    def action_refused(from, meta, %{test_pid: pid}), do: send(pid, {:refused, from, meta})
  end

  defp state(opts) do
    {:ok, fake} = Fake.start_link()

    config =
      opts
      |> Map.new()
      |> Map.merge(%{
        client: Fake,
        client_opts: [fake: fake],
        binding_authority: :telegram_ingress,
        rate_per_sec: 1_000,
        delivery_effects: {Effects, %{test_pid: self()}}
      })

    {fake, Sender.new(config)}
  end

  defp emit(from, state, extra \\ %{}) do
    Sender.handle_message(
      from,
      Map.merge(%{"action" => "emit", "conversation_id" => @cid, "text" => "Status"}, extra),
      state
    )
  end

  defp error({:reply, body, _state}), do: Jason.decode!(body)["error"]
  defp error(_other), do: nil

  defp bind(state, slot, cid) do
    {:noreply, state} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "bind_session", "slot" => slot, "conversation_id" => cid},
        state
      )

    state
  end

  test "emit is a registered sender action" do
    assert "emit" in Sender.interface().actions
    assert Actions.classify("emit") != :unknown
  end

  test "an emitter sends text with buttons to an explicit conversation" do
    {fake, s} = state(emit_sources: [:reminders])
    buttons = [[%{"text" => "Open", "callback_data" => "app:open"}]]

    assert {:noreply, _} = emit(:reminders, s, %{"buttons" => buttons})
    assert [%{method: :send_message, payload: payload}] = Fake.calls(fake)
    assert payload.chat_id == "42"
    assert payload.text == "Status"
    assert inspect(payload.reply_markup) =~ "app:open"
    assert_received {:logical, @cid, %{origin: :emit, from: :reminders}}
  end

  test "an emitter sends a photo and a card" do
    {fake, s} = state(emit_sources: ["reminders"])

    assert {:noreply, _} = emit(:reminders, s, %{"photo" => "https://example.com/p.jpg"})
    assert [%{method: :send_photo}] = Fake.calls(fake)

    card = %{"type" => "card", "title" => "Reminder", "body" => "Stand-up in 5"}

    assert {:noreply, _} =
             emit(:reminders, s, %{"card" => card})

    assert length(Fake.calls(fake)) == 2
  end

  test "emit uses the normal chunking path" do
    {fake, s} = state(emit_sources: [:reminders])
    assert {:noreply, _} = emit(:reminders, s, %{"text" => String.duplicate("a", 5000)})
    assert length(Fake.calls(fake)) == 2
  end

  test "emit still validates the conversation id" do
    {fake, s} = state(emit_sources: [:reminders])

    assert error(emit(:reminders, s, %{"conversation_id" => "nope"})) ==
             ":invalid_conversation_id"

    assert error(emit(:reminders, s, %{"conversation_id" => nil})) ==
             ":invalid_conversation_id"

    assert Fake.calls(fake) == []
  end

  test "unlisted sources, send_sources and agent slots cannot emit" do
    {fake, s} = state(emit_sources: [:reminders, @slot], send_sources: [:worker])

    assert error(emit(:stranger, s)) == ":unauthorized_target"
    assert error(emit(:worker, s)) == ":unauthorized_target"
    assert error(emit(:telegram_ingress, s)) == ":unauthorized_target"
    assert error(emit(@slot, s)) == ":unbound_slot"
    assert error(emit(@slot, bind(s, @slot, "tg:1:0"))) == ":unauthorized_target"
    assert error(emit(:internal, s)) == ":unauthorized_target"
    assert Fake.calls(fake) == []
    assert_received {:refused, :stranger, %{action: "emit", reason: :unauthorized_target}}
  end

  test "emit neither consumes nor is blocked by a pending agent reply or spam window" do
    {fake, s} = state(emit_sources: [:reminders])
    s = bind(s, @slot, @cid)

    # inbound turn: one reply owed to the conversation
    {:noreply, s} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "typing", "conversation_id" => @cid, "message_id" => 7},
        s
      )

    {:noreply, s} = emit(:reminders, s, %{"text" => "emit 1"})
    assert s.owed[@cid] == 1
    refute Map.has_key?(s.last_reply_ms, @cid)

    # the agent's reply still goes out and settles the turn
    {:noreply, s} =
      Sender.handle_message(@slot, %{"action" => "reply", "text" => "answer"}, s)

    assert Map.get(s.owed, @cid, 0) == 0

    # a second agent reply in the spam window is held, but emits still deliver
    {:noreply, s} = Sender.handle_message(@slot, %{"action" => "reply", "text" => "again"}, s)
    {:noreply, _} = emit(:reminders, s, %{"text" => "emit 2"})

    texts =
      Fake.calls(fake)
      |> Enum.filter(&(&1.method == :send_message))
      |> Enum.map(& &1.payload.text)

    assert texts == ["emit 1", "answer", "emit 2"]
  end

  test "emit neither consumes nor is blocked by the turn clamp" do
    {fake, s} = state(emit_sources: [:reminders])

    {:noreply, s} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "turn", "slot" => @slot, "conversation_id" => @cid},
        s
      )

    {:noreply, s} = emit(:reminders, s, %{"text" => "emit 1"})
    {:noreply, s} = Sender.handle_message(@slot, %{"action" => "reply", "text" => "answer"}, s)
    {:noreply, s} = Sender.handle_message(@slot, %{"action" => "reply", "text" => "extra"}, s)
    {:noreply, _} = emit(:reminders, s, %{"text" => "emit 2"})

    texts =
      Fake.calls(fake)
      |> Enum.filter(&(&1.method == :send_message))
      |> Enum.map(& &1.payload.text)

    assert texts == ["emit 1", "answer", "emit 2"]
  end
end
