defmodule Genswarms.Telegram.SessionRuntimeEventsTest do
  use ExUnit.Case
  @moduletag :capture_log

  alias Genswarms.Telegram.SessionRuntime.Default

  setup do
    root = Path.join(System.tmp_dir!(), "gst-rt-events-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    test_pid = self()

    opts = %{
      workspace_root: root,
      slot_prefix: "ev#{System.unique_integer([:positive])}",
      deliver: fn _session, _text -> :ok end,
      runtime_events: fn event, session, ctx -> send(test_pid, {:rt, event, session, ctx}) end
    }

    {:ok, opts: opts}
  end

  test "cold spawn start fires once, before the first delivery", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c1", opts)
    assert_received {:rt, :cold_spawn_started, %{conversation_id: "c1", slot: slot}, %{}}
    assert slot == session.slot

    {:ok, _} = Default.ensure_session("c1", opts)
    refute_received {:rt, :cold_spawn_started, _, _}
  end

  test "busy, initializing and failed delivery outcomes are reported", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c2", opts)
    assert_received {:rt, :cold_spawn_started, _, _}

    for {result, event} <- [
          {{:error, :inbox_full}, :session_busy},
          {{:error, :agent_initializing}, :delivery_delayed},
          {{:error, :agent_stopped}, :delivery_failed}
        ] do
      opts = %{opts | deliver: fn _s, _t -> result end}
      assert Default.deliver_to_session(session, "hi", opts) == result
      {:error, reason} = result
      assert_received {:rt, ^event, %{conversation_id: "c2"}, %{reason: ^reason}}
    end

    assert Default.deliver_to_session(session, "hi", opts) == :ok
    refute_received {:rt, _, _, _}
  end

  test "an exiting delivery is reported and the exit is preserved", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c3", opts)
    opts = %{opts | deliver: fn _s, _t -> exit(:timeout) end}

    assert catch_exit(Default.deliver_to_session(session, "hi", opts)) == :timeout

    assert_received {:rt, :delivery_failed, %{conversation_id: "c3"},
                     %{reason: {:exit, :timeout}}}
  end

  test "hook context carries runtime state, never message text", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c4", opts)
    opts = %{opts | deliver: fn _s, _t -> {:error, :inbox_full} end}
    Default.deliver_to_session(session, "secret user text", opts)

    assert_received {:rt, :session_busy, session_arg, ctx}
    refute inspect({session_arg, ctx}) =~ "secret user text"
  end

  test "failure reasons are classified, never leaking call args or text", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c7", opts)
    text = "secret user text"
    call = {GenServer, :call, [{:via, Registry, {:r, :slot}}, {:send_task, text, nil}, 5000]}

    for {deliver, expected} <- [
          {fn _s, t ->
             exit({:timeout, put_elem(call, 2, [:via, {:send_task, t, nil}, 5000])})
           end, {:exit, :timeout}},
          {fn _s, _t -> exit({:noproc, call}) end, {:exit, :noproc}},
          {fn _s, _t -> exit({%{text: text}, call}) end, {:exit, :error}},
          {fn _s, t -> {:error, {:send_failed, t}} end, :send_failed},
          {fn _s, t -> {:error, t} end, :error}
        ] do
      o = %{opts | deliver: deliver}

      try do
        Default.deliver_to_session(session, text, o)
      catch
        :exit, _ -> :ok
      end

      assert_received {:rt, :delivery_failed, session_arg, ctx}
      assert ctx == %{reason: expected}
      refute inspect({session_arg, ctx}) =~ text
    end
  end

  test "a crashing hook never breaks the runtime", %{opts: opts} do
    opts = %{opts | runtime_events: fn _, _, _ -> raise "boom" end}
    assert {:ok, session} = Default.ensure_session("c5", opts)
    assert Default.deliver_to_session(session, "hi", opts) == :ok

    opts = %{opts | runtime_events: fn _, _, _ -> exit(:boom) end}
    failing = %{opts | deliver: fn _s, _t -> {:error, :inbox_full} end}
    assert Default.deliver_to_session(session, "hi", failing) == {:error, :inbox_full}
  end

  test "no hook configured stays quiet and unchanged", %{opts: opts} do
    opts = Map.delete(opts, :runtime_events)
    assert {:ok, session} = Default.ensure_session("c6", opts)
    failing = %{opts | deliver: fn _s, _t -> {:error, :inbox_full} end}
    assert Default.deliver_to_session(session, "hi", failing) == {:error, :inbox_full}
    refute_received {:rt, _, _, _}
  end

  test "ingress session_opts reach the hook end to end", %{opts: opts} do
    dir = opts.workspace_root
    Application.put_env(:genswarms_telegram, :state_dir, dir)
    on_exit(fn -> Application.delete_env(:genswarms_telegram, :state_dir) end)
    {:ok, fake} = Genswarms.Telegram.Client.Fake.start_link()
    test_pid = self()

    {:ok, ingress} =
      Genswarms.Telegram.Objects.Ingress.init(%{
        bot_token: "token",
        client: Genswarms.Telegram.Client.Fake,
        client_opts: [fake: fake],
        session_opts: %{
          opts
          | deliver: fn _s, _t ->
              send(test_pid, :delivered)
              {:error, :inbox_full}
            end
        },
        binding_sinks: [],
        bot_username: "NeutralBot",
        inject_sources: [:consumer]
      })

    update = %{
      "update_id" => 1,
      "message" => %{
        "message_id" => 1,
        "chat" => %{"id" => 77},
        "from" => %{"id" => 5, "is_bot" => false, "first_name" => "T"},
        "text" => "hello"
      }
    }

    Genswarms.Telegram.Objects.Ingress.handle_message(
      :consumer,
      %{"action" => "inject_update", "update" => update},
      ingress
    )

    # Strict mailbox order: assert_received/assert_receive scan the whole
    # mailbox, so only an ordered list proves cold spawn precedes delivery.
    assert [
             {:rt, :cold_spawn_started, %{conversation_id: "tg:77:0"}, _},
             :delivered,
             {:rt, :session_busy, %{conversation_id: "tg:77:0"}, %{reason: :inbox_full}}
           ] = drain()
  end

  defp drain do
    receive do
      msg when msg == :delivered or elem(msg, 0) == :rt -> [msg | drain()]
    after
      0 -> []
    end
  end
end
