defmodule Genswarms.Telegram.SenderEmitSourcesTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  @cid "tg:42:0"

  defp state(opts) do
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

  defp send_as(from, state, extra \\ %{}) do
    Sender.handle_message(
      from,
      Map.merge(%{"action" => "send", "conversation_id" => @cid, "text" => "hi"}, extra),
      state
    )
  end

  defp error({:reply, body, _state}), do: Jason.decode!(body)["error"]
  defp error(_other), do: nil

  test "emit_sources are normalized to strings" do
    {_fake, s} = state(emit_sources: [:reminders, "alerts"])
    assert s.emit_sources == ["reminders", "alerts"]
    {_fake, s} = state(%{})
    assert s.emit_sources == []
  end

  test "a configured emitter may target an explicit conversation_id (atom or string)" do
    for {configured, caller} <- [{:reminders, "reminders"}, {"reminders", :reminders}] do
      {fake, s} = state(emit_sources: [configured])
      assert {:noreply, _} = send_as(caller, s)
      assert [%{method: :send_message} = call] = Fake.calls(fake)
      assert inspect(call) =~ "42"
    end
  end

  test "emitters reach the send path beyond plain text" do
    {fake, s} = state(emit_sources: [:reminders])

    card = %{"type" => "card", "title" => "Reminder", "body" => "Stand-up in 5"}

    assert {:noreply, _} =
             Sender.handle_message(
               :reminders,
               %{"action" => "send_card", "conversation_id" => @cid, "card" => card},
               s
             )

    assert Fake.calls(fake) != []
  end

  test "an emitter still needs a valid conversation_id" do
    {fake, s} = state(emit_sources: [:reminders])

    assert error(send_as(:reminders, s, %{"conversation_id" => "nope"})) ==
             ":invalid_conversation_id"

    assert Fake.calls(fake) == []
  end

  test "unlisted objects are refused without a Bot API call" do
    {fake, s} = state(emit_sources: [:reminders])
    assert error(send_as(:stranger, s)) == ":unauthorized_target"
    assert Fake.calls(fake) == []
  end

  test "agent slot names never become emitters, even when listed" do
    {fake, s} = state(emit_sources: ["telegram_agent_0", :telegram_agent_1])
    assert error(send_as("telegram_agent_0", s)) == ":unbound_slot"
    assert error(send_as(:telegram_agent_1, s)) == ":unbound_slot"
    assert Fake.calls(fake) == []

    # a bound slot listed as an emitter stays pinned to its bound conversation
    {:noreply, s} =
      Sender.handle_message(
        :telegram_ingress,
        %{
          "action" => "bind_session",
          "slot" => "telegram_agent_0",
          "conversation_id" => "tg:1:0"
        },
        s
      )

    assert {:noreply, _} = send_as("telegram_agent_0", s)
    assert [call] = Fake.calls(fake)
    refute inspect(call) =~ "42"
  end

  test "emit authority is separate from progress and slot_reply authority" do
    {fake, s} = state(emit_sources: [:reminders])

    assert error(
             Sender.handle_message(
               :reminders,
               %{"action" => "progress", "conversation_id" => @cid, "text" => "50%"},
               s
             )
           ) == ":unauthorized_target"

    assert error(
             Sender.handle_message(
               :reminders,
               %{"action" => "slot_reply", "slot" => "telegram_agent_0", "content" => "x"},
               s
             )
           ) == ":unauthorized_slot_reply"

    assert Fake.calls(fake) == []
  end

  test "capabilities list send actions for an emitter" do
    {_fake, s} = state(emit_sources: [:reminders])
    {:reply, body, _} = Sender.handle_message(:reminders, %{"action" => "capabilities"}, s)
    assert body =~ "\"send\""
  end

  test "emitters cannot edit, react or stop messages" do
    {fake, s} = state(emit_sources: [:reminders])

    for action <-
          ~w(edit_message edit_caption edit_reply_markup edit_card stop_poll edit_live_location set_reaction) do
      msg = %{
        "action" => action,
        "conversation_id" => @cid,
        "message_id" => 1,
        "text" => "x",
        "reaction" => "👍"
      }

      assert error(Sender.handle_message(:reminders, msg, s)) == ":unauthorized_target", action
    end

    assert Fake.calls(fake) == []

    {:reply, body, _} = Sender.handle_message(:reminders, %{"action" => "capabilities"}, s)
    refute body =~ "\"edit_message\""
    refute body =~ "\"set_reaction\""
  end
end
