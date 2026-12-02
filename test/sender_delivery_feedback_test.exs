defmodule Genswarms.Telegram.SenderDeliveryFeedbackTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  @cid "tg:123:0"
  @slot "telegram_agent_0"
  @track %{"kind" => "status", "id" => "abc"}

  defp state(opts \\ []) do
    {:ok, fake} = Fake.start_link()

    config =
      opts
      |> Map.new()
      |> Map.merge(%{
        client: Fake,
        client_opts: [fake: fake],
        binding_authority: :telegram_ingress,
        rate_per_sec: 1_000
      })

    {fake, Sender.new(config)}
  end

  defp msg(action, extra),
    do: Map.merge(%{"action" => action, "conversation_id" => @cid, "text" => "Status"}, extra)

  defp call(from, action, s, extra \\ %{}),
    do: Sender.handle_message(from, Jason.encode!(msg(action, extra)), s)

  defp feedback({:send, to, body, _state}), do: {to, Jason.decode!(body)}

  test "tracked emit reports delivery_sent to the requester" do
    {fake, s} = state(emit_sources: [:reminders])
    Fake.push_response(fake, {:ok, %{"message_id" => 789}})

    assert {:reminders, body} = feedback(call(:reminders, "emit", s, %{"track" => @track}))

    assert body == %{
             "action" => "delivery_sent",
             "track" => @track,
             "conversation_id" => @cid,
             "message_id" => 789,
             "kind" => "text",
             "status" => "sent"
           }
  end

  test "tracked send from a send source reports feedback; photo kind" do
    {fake, s} = state(send_sources: [:worker])
    Fake.push_response(fake, {:ok, %{"message_id" => 5}})

    assert {:worker, %{"message_id" => 5, "kind" => "photo", "track" => "t-1"}} =
             feedback(
               call(:worker, "send", s, %{
                 "track" => "t-1",
                 "photo" => "https://example.com/p.jpg"
               })
             )
  end

  test "tracked card emit reports the card kind" do
    {fake, s} = state(emit_sources: [:reminders])
    Fake.push_response(fake, {:ok, %{"message_id" => 9}})
    card = %{"type" => "card", "title" => "T", "body" => "B"}

    assert {:reminders, %{"kind" => "card", "message_id" => 9}} =
             feedback(call(:reminders, "emit", s, %{"track" => @track, "card" => card}))
  end

  test "untracked send produces no feedback" do
    {fake, s} = state(emit_sources: [:reminders])
    assert {:noreply, _} = call(:reminders, "emit", s)
    assert {:noreply, _} = call(:reminders, "send", s)
    assert length(Fake.calls(fake)) == 2
  end

  test "a response without message_id produces no feedback" do
    {fake, s} = state(emit_sources: [:reminders])
    Fake.push_response(fake, {:ok, true})
    assert {:noreply, _} = call(:reminders, "emit", s, %{"track" => @track})
  end

  test "a failed send reports no success and stays visible in audit" do
    {fake, s} = state(emit_sources: [:reminders])
    Fake.push_response(fake, {:error, {:failed, 400, "Bad Request: chat not found"}})
    assert {:noreply, s} = call(:reminders, "emit", s, %{"track" => @track})
    assert [%{conversation_id: @cid, result: {:error, _}}] = s.sent
  end

  test "a stale success never leaks into a later failed tracked send" do
    {fake, s} = state(emit_sources: [:reminders])
    assert {:noreply, s} = call(:reminders, "emit", s)
    Fake.push_response(fake, {:error, {:failed, 400, "Bad Request"}})
    assert {:noreply, _} = call(:reminders, "emit", s, %{"track" => @track})
  end

  test "unauthorized sources get an error and no send or feedback" do
    {fake, s} = state(emit_sources: [:reminders])

    assert {:reply, body, _} = call(:stranger, "emit", s, %{"track" => @track})
    assert Jason.decode!(body)["error"] == ":unauthorized_target"
    assert {:reply, _, _} = call(:stranger, "send", s, %{"track" => @track})
    assert Fake.calls(fake) == []
  end

  test "agent slots never receive feedback" do
    {fake, s} = state(emit_sources: [:reminders])

    {:noreply, s} =
      Sender.handle_message(
        :telegram_ingress,
        %{"action" => "bind_session", "slot" => @slot, "conversation_id" => @cid},
        s
      )

    assert {:noreply, _} = call(@slot, "send", s, %{"track" => @track})
    assert [_] = Fake.calls(fake)
  end

  test "invalid track values are refused before any Bot API call" do
    {fake, s} = state(emit_sources: [:reminders])
    huge = %{"id" => String.duplicate("x", 2_000)}

    for bad <- [huge, 42, [1, 2], true] do
      assert {:reply, body, _} = call(:reminders, "emit", s, %{"track" => bad})
      assert Jason.decode!(body)["error"] == ":invalid_track"
    end

    # non-JSON terms from an in-process caller must not crash the sender
    raw = Map.put(msg("emit", %{}), "track", %{"pid" => self()})
    assert {:reply, body, _} = Sender.handle_message(:reminders, raw, s)
    assert Jason.decode!(body)["error"] == ":invalid_track"
    assert Fake.calls(fake) == []
  end

  test "track is ignored on other actions" do
    {fake, s} = state()

    assert {:noreply, _} =
             Sender.handle_message(
               :telegram_ingress,
               %{"action" => "typing", "conversation_id" => @cid, "track" => 42},
               s
             )

    assert Enum.all?(Fake.calls(fake), &(&1.method == :send_chat_action))
  end
end
