defmodule Genswarms.Telegram.SenderStateDrainTest do
  @moduledoc """
  Drives many conversations through mixed reply lifecycles, then asserts that
  every per-conversation and per-slot map in the sender state drains. Every
  state key must be classified below: a new key without cleanup (or without a
  conscious "retained and bounded" entry) fails this test.
  """
  use ExUnit.Case, async: true

  alias Genswarms.Telegram.Objects.Sender

  @ttl 150
  @slots ~w(telegram_agent_0 telegram_agent_1 telegram_agent_2)

  # must be empty once every conversation has finished and its timers fired
  @drained ~w(slots turns credited typing chat_leases ingress_typing typing_refs owed
              last_reply_ms last_reply_sig held progress)a

  # intentionally retained, each with a bound asserted below
  @retained ~w(sent inbound own_messages window outbox pumping)a

  @config ~w(bot_ref token client client_opts dry_run rate_per_sec binding_authority
             slot_prefix turn_ttl_ms send_sources progress_sources typing_sources
             chat_action_sources batch_sources slot_reply_sources emit_sources
             slot_reply_validators agent_surface named_surface action_grants audit_sources
             own_message_window delivery_effects agent_card_guard identity_sink
             progress_min_interval_ms progress_max_edits progress_ttl_ms outbox_max)a

  defp ingress(s, msg) do
    {:noreply, s} = Sender.handle_message(:telegram_ingress, msg, s)
    s
  end

  defp typing(s, cid, id),
    do: ingress(s, %{"action" => "typing", "conversation_id" => cid, "message_id" => id})

  defp turn(s, slot, cid, id) do
    msg = %{"action" => "turn", "slot" => slot, "conversation_id" => cid}
    ingress(s, if(id, do: Map.put(msg, "reply_to_message_id", id), else: msg))
  end

  defp call(s, from, msg) do
    case Sender.handle_message(from, msg, s) do
      {:noreply, s} -> s
      {:reply, _body, s} -> s
    end
  end

  defp reply(s, slot, n) do
    Enum.reduce(1..n, s, fn _, s ->
      call(s, String.to_atom(slot), %{
        "action" => "reply",
        "text" => "r#{System.unique_integer([:positive])}"
      })
    end)
  end

  defp lease(s, slot, state),
    do: call(s, :helper, %{"action" => "chat_action", "slot" => slot, "state" => state})

  defp lifecycle(s, i) do
    slot = Enum.at(@slots, rem(i, length(@slots)))
    a = "tg:#{100 + i}:0"
    b = "tg:#{100 + i}:1"

    case rem(i, 8) do
      0 ->
        s = Enum.reduce(1..3, s, &typing(&2, a, &1))
        s = Enum.reduce(1..3, s, &turn(&2, slot, a, &1))
        reply(s, slot, 3)

      1 ->
        s = Enum.reduce(1..9, s, &turn(&2, slot, a, &1))
        s = Enum.reduce(1..9, s, &typing(&2, a, &1))
        reply(s, slot, 9)

      2 ->
        s = Enum.reduce(1..22, s, &typing(&2, a, &1))
        s = Enum.reduce(1..22, s, &turn(&2, slot, a, &1))
        # 20 kept by the bound, plus two suppressed extras
        reply(s, slot, 22)

      3 ->
        s
        |> turn(slot, a, 1)
        |> turn(slot, a, 1)
        |> typing(a, 1)
        |> turn(slot, a, 1)
        |> turn(slot, a, nil)
        |> reply(slot, 3)

      4 ->
        s = s |> typing(a, 1) |> turn(slot, a, 1) |> turn(slot, a, 2)
        Process.sleep(@ttl + 30)
        s |> turn(slot, a, 2) |> turn(slot, a, 3) |> reply(slot, 3)

      5 ->
        s
        |> turn(slot, a, 1)
        |> turn(slot, a, 2)
        |> typing(b, 3)
        |> turn(slot, b, 3)
        |> turn(slot, a, 4)
        |> reply(slot, 2)

      6 ->
        s
        |> turn(slot, a, 1)
        |> lease(slot, "start")
        |> lease(slot, "stop")
        |> lease(slot, "start")
        |> reply(slot, 1)
        |> turn(slot, a, 2)
        |> lease(slot, "start")
        |> reply(slot, 2)

      7 ->
        s
        |> typing(a, 1)
        |> ingress(%{"action" => "bind_session", "slot" => slot, "conversation_id" => a})
        |> reply(slot, 3)
        |> call(:helper, %{"action" => "slot_reply", "slot" => slot, "content" => "helper note"})
        |> typing(a, 2)
        |> reply(slot, 1)
    end
  end

  # deliver every timer the sender would still receive, until nothing changes
  defp fire_timers(s, rounds \\ 100)
  defp fire_timers(_s, 0), do: flunk("sender timers never settled")

  defp fire_timers(s, rounds) do
    msgs =
      Enum.map(s.typing_refs, fn {cid, ref} -> {:typing, cid, ref} end) ++
        Enum.map(Map.keys(s.held), &{:flush_held, &1}) ++
        Enum.map(s.last_reply_ms, fn {cid, t} -> {:forget_reply, cid, t} end)

    next =
      Enum.reduce(msgs, s, fn msg, s ->
        {:noreply, s} = Sender.handle_info(msg, s)
        s
      end)

    if next == s, do: s, else: fire_timers(next, rounds - 1)
  end

  test "every per-conversation and per-slot map drains after mixed lifecycles" do
    s =
      Sender.new(%{
        dry_run: true,
        rate_per_sec: 0,
        turn_ttl_ms: @ttl,
        chat_action_sources: [:helper],
        slot_reply_sources: [:helper]
      })

    s = Enum.reduce(1..64, s, &lifecycle(&2, &1))
    s = Enum.reduce(@slots, s, &ingress(&2, %{"action" => "unbind_session", "slot" => &1}))
    s = fire_timers(s)

    assert MapSet.new(Map.keys(s)) == MapSet.new(@drained ++ @retained ++ @config),
           "classify every sender state key in this test"

    for key <- @drained do
      assert Enum.empty?(Map.fetch!(s, key)),
             "#{key} did not drain: #{inspect(Map.fetch!(s, key))}"
    end

    assert length(s.sent) <= 1_000

    assert map_size(s.inbound) <= 2_049 and
             Enum.all?(s.inbound, fn {_, ids} -> length(ids) <= 8 end)

    assert Enum.all?(Map.keys(s.own_messages), &(&1 in @slots))
    assert Enum.all?(s.own_messages, fn {_, ids} -> length(ids) <= s.own_message_window end)
    assert s.window == []
    assert :queue.is_empty(s.outbox)
    assert s.pumping == false
  end
end
