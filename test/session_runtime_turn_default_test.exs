defmodule Genswarms.Telegram.SessionRuntimeTurnDefaultTest do
  @moduledoc """
  Ingress hands the inbound message id to `bind_session/4` so the default
  runtime's `turn` can thread the agent's one reply to the user's message.
  """
  use ExUnit.Case, async: false

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Ingress
  alias Genswarms.Telegram.Store.File, as: FileStore

  @sink :session_runtime_turn_default_sink

  defmodule BindSpy do
    @behaviour Genswarms.Telegram.SessionRuntime
    @impl true
    def ensure_session(cid, _opts),
      do: {:ok, %{slot: :telegram_agent_0, conversation_id: cid, fresh?: false}}

    @impl true
    def bind_session(_s, _cid, _sinks, opts) do
      send(:session_runtime_turn_default_sink, {:bind_opts, opts})
      :ok
    end

    @impl true
    def deliver_to_session(_s, _t, _o), do: :ok
    @impl true
    def teardown_session(_s, _r, _o), do: :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "gst-turn-default-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:genswarms_telegram, :state_dir, dir)
    Process.register(self(), @sink)

    on_exit(fn ->
      Application.delete_env(:genswarms_telegram, :state_dir)
      File.rm_rf(dir)
    end)

    {:ok, fake} = Fake.start_link()

    state =
      Ingress.new(%{
        client: Fake,
        client_opts: [fake: fake],
        store: FileStore,
        bot_ref: "bot-turn-#{System.unique_integer([:positive])}",
        fail_open_without_username?: true,
        session_runtime: BindSpy,
        memory_policy: :none,
        wake_sources: [:ops],
        inject_sources: [:tester]
      })

    {:ok, state: state}
  end

  test "a user message's id reaches bind_session as reply_to_message_id", %{state: state} do
    update = %{
      "update_id" => 1,
      "message" => %{
        "message_id" => 456,
        "chat" => %{"id" => 123, "type" => "private"},
        "from" => %{"id" => 7},
        "text" => "hi"
      }
    }

    Ingress.handle_message(:tester, %{"action" => "inject_update", "update" => update}, state)

    assert_receive {:bind_opts, %{reply_to_message_id: 456}}
  end

  test "an operator wake has no inbound message to thread to", %{state: state} do
    wake = %{"action" => "agent_wake", "conversation_id" => "tg:123:0", "prompt" => "nudge"}
    Ingress.handle_message(:ops, wake, state)

    assert_receive {:bind_opts, opts}
    assert opts.reply_to_message_id == nil
  end
end
