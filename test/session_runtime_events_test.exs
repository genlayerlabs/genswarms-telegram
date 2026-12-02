defmodule Genswarms.Telegram.SessionRuntimeEventsTest do
  use ExUnit.Case, async: true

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
    assert_received {:rt, :delivery_failed, %{conversation_id: "c3"}, %{reason: {:exit, :timeout}}}
  end

  test "hook context carries runtime state, never message text", %{opts: opts} do
    {:ok, session} = Default.ensure_session("c4", opts)
    opts = %{opts | deliver: fn _s, _t -> {:error, :inbox_full} end}
    Default.deliver_to_session(session, "secret user text", opts)

    assert_received {:rt, :session_busy, session_arg, ctx}
    refute inspect({session_arg, ctx}) =~ "secret user text"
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
end
