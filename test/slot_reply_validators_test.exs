defmodule Genswarms.Telegram.SlotReplyValidatorsTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Sender

  defmodule Guard do
    def short_notice?(content, max), do: byte_size(content) <= max
  end

  defmodule RefusalEffects do
    def before_send(_payload), do: :ok
    def after_send(_payload, _response), do: :ok
    def delivery_failed(_payload, _reason), do: :ok
    def redact_outbound(text, _meta), do: text

    def action_refused(from, meta, %{test_pid: pid}) do
      send(pid, {:action_refused, from, meta})
      :ok
    end
  end

  defp state(config) do
    {:ok, fake} = Fake.start_link()

    state =
      Sender.new(
        Map.merge(
          %{
            client: Fake,
            client_opts: [fake: fake],
            rate_per_sec: 1_000,
            delivery_effects: {RefusalEffects, %{test_pid: self()}}
          },
          config
        )
      )

    {fake, %{state | slots: %{"telegram_agent_0" => "tg:123:0"}}}
  end

  defp slot_reply(state, from, content) do
    Sender.handle_message(
      from,
      %{"action" => "slot_reply", "slot" => "telegram_agent_0", "content" => content},
      state
    )
  end

  test "a source validator can approve content the default would reject" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper],
        slot_reply_validators: %{helper: fn content -> content =~ "tg:" end}
      })

    assert {:noreply, _state} = slot_reply(state, :helper, "see tg: docs")
    assert [%{method: :send_message}] = Fake.calls(fake)
  end

  test "an MFA validator receives the content followed by its extra args" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper],
        slot_reply_validators: %{helper: {Guard, :short_notice?, [5]}}
      })

    assert {:noreply, state} = slot_reply(state, :helper, "ok")
    assert {:reply, body, _state} = slot_reply(state, :helper, "too long")
    assert Jason.decode!(body)["error"] == ":invalid_slot_reply"
    assert length(Fake.calls(fake)) == 1
  end

  test "a rejecting validator makes no Bot API call and is visible in audit and status" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper],
        slot_reply_validators: %{helper: fn _content -> false end}
      })

    assert {:reply, body, state} = slot_reply(state, :helper, "hello")
    assert Jason.decode!(body)["error"] == ":invalid_slot_reply"
    assert Fake.calls(fake) == []

    assert_received {:action_refused, :helper,
                     %{action: "slot_reply", reason: :slot_reply_rejected}}

    assert [%{conversation_id: "tg:123:0", result: {:error, :slot_reply_rejected}}] = state.sent

    assert [%{data: %{items: [%{session_id: "tg:123:0", status: "slot_reply_rejected"}]}}] =
             Sender.dashboard(state)
  end

  test "a raising validator rejects instead of crashing the sender" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper],
        slot_reply_validators: %{helper: fn _content -> raise "boom" end}
      })

    assert {:reply, body, _state} = slot_reply(state, :helper, "hello")
    assert Jason.decode!(body)["error"] == ":invalid_slot_reply"
    assert Fake.calls(fake) == []
  end

  test "sources without a validator keep the default validation" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper, :other],
        slot_reply_validators: %{other: fn _content -> true end}
      })

    assert {:reply, body, state} = slot_reply(state, :helper, "tg:999:0")
    assert Jason.decode!(body)["error"] == ":invalid_slot_reply"
    assert {:reply, _body, state} = slot_reply(state, :helper, String.duplicate("a", 501))
    assert {:noreply, _state} = slot_reply(state, :helper, "fine")
    assert [%{method: :send_message}] = Fake.calls(fake)
  end

  test "agent-like origins cannot slot_reply even when listed and approved" do
    {fake, state} =
      state(%{
        slot_reply_sources: ["telegram_agent_0", "telegram_agent_9"],
        slot_reply_validators: %{
          "telegram_agent_0" => fn _ -> true end,
          "telegram_agent_9" => fn _ -> true end
        }
      })

    for agent <- ["telegram_agent_0", "telegram_agent_9"] do
      assert {:reply, body, _state} = slot_reply(state, agent, "hello")
      assert Jason.decode!(body)["error"] in [":unauthorized_slot_reply", ":unbound_slot"]
    end

    assert Fake.calls(fake) == []
  end

  test "a throwing or exiting validator rejects instead of crashing the sender" do
    for validator <- [fn _ -> throw(:nope) end, fn _ -> exit(:timeout) end] do
      {fake, state} =
        state(%{slot_reply_sources: [:helper], slot_reply_validators: %{helper: validator}})

      assert {:reply, body, _state} = slot_reply(state, :helper, "hello")
      assert Jason.decode!(body)["error"] == ":invalid_slot_reply"
      assert Fake.calls(fake) == []
    end
  end

  test "validators config accepts a keyword list or nil and rejects bad shapes at boot" do
    {fake, state} =
      state(%{slot_reply_sources: [:helper], slot_reply_validators: [helper: fn _ -> false end]})

    assert {:reply, _body, _state} = slot_reply(state, :helper, "hello")
    assert Fake.calls(fake) == []

    {fake, state} = state(%{slot_reply_sources: [:helper], slot_reply_validators: nil})
    assert {:noreply, _state} = slot_reply(state, :helper, "hello")
    assert length(Fake.calls(fake)) == 1

    for bad <- ["nope", %{helper: fn _a, _b -> true end}, %{helper: {Guard, :x}}] do
      assert_raise ArgumentError, fn -> state(%{slot_reply_validators: bad}) end
    end
  end

  test "validator keys match sources regardless of atom or string form" do
    {fake, state} =
      state(%{
        slot_reply_sources: [:helper],
        slot_reply_validators: %{"helper" => fn _ -> false end}
      })

    assert {:reply, _body, _state} = slot_reply(state, :helper, "hello")
    assert Fake.calls(fake) == []
  end

  test "a bound slot with a non-prefixed name cannot slot_reply into another slot" do
    {fake, state} = state(%{slot_reply_sources: ["worker_0"]})
    state = %{state | slots: Map.put(state.slots, "worker_0", "tg:555:0")}

    assert {:reply, body, _state} = slot_reply(state, "worker_0", "hello")
    assert Jason.decode!(body)["error"] == ":unauthorized_slot_reply"
    assert Fake.calls(fake) == []
  end
end
