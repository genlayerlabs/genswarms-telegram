defmodule Genswarms.Telegram.IngressSpamGuardTest do
  use ExUnit.Case

  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Ingress
  alias Genswarms.Telegram.Store.File, as: FileStore

  defmodule Runtime do
    @behaviour Genswarms.Telegram.SessionRuntime
    @impl true
    def ensure_session(cid, opts) do
      send(opts.parent, {:ensure_session, cid})
      {:ok, %{slot: :slot_spam, conversation_id: cid, workspace: nil}}
    end

    @impl true
    def bind_session(_s, _c, _sinks, _o), do: :ok
    @impl true
    def deliver_to_session(_s, text, opts) do
      fails = Map.get(opts, :fails)

      if fails && :counters.get(fails, 1) > 0 do
        :counters.sub(fails, 1, 1)
        {:error, :inbox_full}
      else
        send(opts.parent, {:delivered, text}) && :ok
      end
    end

    @impl true
    def teardown_session(_s, _r, _o), do: :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "gst-spam-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:genswarms_telegram, :state_dir, dir)

    on_exit(fn ->
      Application.delete_env(:genswarms_telegram, :state_dir)
      File.rm_rf(dir)
    end)

    {:ok, fake} = Fake.start_link()
    {:ok, fake: fake}
  end

  defp ingress(fake, extra) do
    Ingress.new(
      Map.merge(
        %{
          client: Fake,
          client_opts: [fake: fake],
          store: FileStore,
          bot_ref: "bot-spam-#{System.unique_integer([:positive])}",
          bot_username: "spambot",
          session_runtime: Runtime,
          session_opts: %{parent: self()},
          inject_sources: [:test]
        },
        extra
      )
    )
  end

  defp send_text(state, text, opts \\ []) do
    id = Keyword.get_lazy(opts, :id, fn -> System.unique_integer([:positive]) end)
    chat_type = Keyword.get(opts, :chat_type, "private")
    chat_id = if chat_type == "private", do: 42, else: -100

    update = %{
      "update_id" => id,
      "message" => %{
        "message_id" => id,
        "chat" => %{"id" => chat_id, "type" => chat_type},
        "from" => %{"id" => 42, "username" => "u42"},
        "text" => text
      }
    }

    msg = Jason.encode!(%{action: "inject_update", update: update})
    {:reply, json, state} = Ingress.handle_message(:test, msg, state)
    {Jason.decode!(json), state}
  end

  defp delivered?(text), do: match?({:delivered, ^text}, receive_delivery())

  defp receive_delivery do
    receive do
      {:delivered, t} -> {:delivered, t}
    after
      50 -> :none
    end
  end

  test "disabled by default: no limits apply", %{fake: fake} do
    state = ingress(fake, %{})
    long = String.duplicate("a", 5_000)

    {reply, state} = send_text(state, long)
    refute reply["skipped"]
    assert delivered?(long)

    Enum.reduce(1..8, state, fn _, st ->
      {reply, st} = send_text(st, "same")
      refute reply["skipped"]
      assert delivered?("same")
      st
    end)
  end

  test "pass: a normal message reaches the session", %{fake: fake} do
    {reply, _} = send_text(ingress(fake, %{spam_guard: true}), "hello")
    refute reply["skipped"]
    assert_received {:ensure_session, _}
    assert delivered?("hello")
  end

  test "length skip never touches the runtime", %{fake: fake} do
    state = ingress(fake, %{spam_guard: %{max_chars: 10}})
    {reply, _} = send_text(state, String.duplicate("x", 11))
    assert reply["skipped"] == "text_too_long"
    refute_received {:ensure_session, _}
  end

  test "rate skip after max_per_min messages", %{fake: fake} do
    state = ingress(fake, %{spam_guard: %{max_per_min: 2, max_repeat: 0}})
    {%{"ok" => true}, state} = send_text(state, "one")
    {%{"ok" => true}, state} = send_text(state, "two")
    assert delivered?("one") and delivered?("two")
    assert_received {:ensure_session, _}
    assert_received {:ensure_session, _}

    {reply, _} = send_text(state, "three")
    assert reply["skipped"] == "per_minute"
    refute delivered?("three")
    refute_received {:ensure_session, _}
  end

  test "repeat skip on normalized duplicates", %{fake: fake} do
    state = ingress(fake, %{spam_guard: %{max_repeat: 2, max_per_min: 0}})
    {_, state} = send_text(state, "Buy NOW")
    {_, state} = send_text(state, "buy   now")
    assert delivered?("Buy NOW") and delivered?("buy   now")
    assert_received {:ensure_session, _}
    assert_received {:ensure_session, _}

    {reply, _} = send_text(state, "BUY now")
    assert reply["skipped"] == "repeat"
    refute delivered?("BUY now")
    refute_received {:ensure_session, _}
  end

  test "runs after addressing: unaddressed group chatter does not use the budget",
       %{fake: fake} do
    state = ingress(fake, %{spam_guard: %{max_per_min: 1}})
    {reply, state} = send_text(state, "chatter", chat_type: "group")
    assert reply["skipped"] == "not_addressed"

    {reply, _} = send_text(state, "@spambot hi", chat_type: "group")
    refute reply["skipped"]
  end

  test "host callback decides instead of the built-in guard", %{fake: fake} do
    guard = fn event -> if event.text == "bad", do: {:skip, :host_policy}, else: :pass end
    state = ingress(fake, %{spam_guard: guard})

    {reply, state} = send_text(state, "bad")
    assert reply["skipped"] == "host_policy"
    refute_received {:ensure_session, _}

    {reply, _} = send_text(state, "good")
    refute reply["skipped"]
  end

  test "whitespace padding does not bypass max_chars", %{fake: fake} do
    state = ingress(fake, %{spam_guard: %{max_chars: 10}})
    {reply, _} = send_text(state, "hi" <> String.duplicate(" ", 20) <> "there")
    assert reply["skipped"] == "text_too_long"
    refute_received {:ensure_session, _}
  end

  test "a crashing host callback fails open", %{fake: fake} do
    for guard <- [
          fn _ -> raise "boom" end,
          fn _ -> throw(:boom) end,
          fn _ -> exit(:boom) end
        ] do
      {reply, _} = send_text(ingress(fake, %{spam_guard: guard}), "hello")
      refute reply["skipped"]
      assert delivered?("hello")
    end
  end

  test "invalid spam_guard values raise at boot", %{fake: fake} do
    for bad <- [
          fn _a, _b -> :pass end,
          "on",
          5,
          [1, 2],
          :yes,
          %{max_per_min: "6"},
          %{window: "60"},
          %{enabled: "false"},
          %{max_repeat: -1},
          %{max_chars: 1.5},
          [window: nil]
        ] do
      assert_raise ArgumentError, fn -> ingress(fake, %{spam_guard: bad}) end
    end

    assert ingress(fake, %{spam_guard: [max_chars: 5]}).spam_guard.max_chars == 5
  end

  test "an unstringifiable host skip reason fails open", %{fake: fake} do
    {reply, _} = send_text(ingress(fake, %{spam_guard: fn _ -> {:skip, %{}} end}), "hello")
    refute reply["skipped"]
    assert delivered?("hello")
  end

  test "failed deliveries do not count toward the repeat limit", %{fake: fake} do
    fails = :counters.new(1, [])
    :counters.put(fails, 1, 3)
    state = ingress(fake, %{spam_guard: true, session_opts: %{parent: self(), fails: fails}})

    state =
      Enum.reduce(1..3, state, fn _, st ->
        {reply, st} = send_text(st, "retry me", id: 777)
        assert reply["ok"] == false
        st
      end)

    {reply, _} = send_text(state, "retry me", id: 777)
    refute reply["skipped"]
    assert delivered?("retry me")
  end

  test "repeat limit above the fixed entry cap is still enforced" do
    alias Genswarms.Telegram.SpamGuard
    cfg = %{max_per_min: 0, max_repeat: 101, max_chars: 0}

    results =
      Enum.map_reduce(1..102, %{}, fn _, acc ->
        case SpamGuard.eval(acc, "k", "same", 1_000, cfg) do
          {:pass, m} -> {:pass, m}
          {:skip, r, m} -> {r, m}
        end
      end)
      |> elem(0)

    assert Enum.count(results, &(&1 == :pass)) == 101
    assert List.last(results) == "repeat"
  end

  test "rate and repeat limits above 1000 raise at boot", %{fake: fake} do
    for bad <- [%{max_per_min: 1_001}, %{max_repeat: 1_001}] do
      assert_raise ArgumentError, fn -> ingress(fake, %{spam_guard: bad}) end
    end

    assert ingress(fake, %{spam_guard: %{max_repeat: 1_000}}).spam_guard.max_repeat == 1_000
  end

  test "buckets store hashes and stay bounded" do
    alias Genswarms.Telegram.SpamGuard
    long = String.duplicate("y", 2_000)

    for {cfg, cap} <- [
          {%{max_per_min: 0, max_repeat: 3, max_chars: 0}, 100},
          {%{max_per_min: 0, max_repeat: 0, max_chars: 0}, 100},
          {%{max_per_min: 5, max_repeat: 0, max_chars: 0}, 5}
        ] do
      map =
        Enum.reduce(1..300, %{}, fn i, acc ->
          case SpamGuard.eval(acc, "k", long <> "#{i}", 1_000, cfg) do
            {:pass, m} -> m
            {:skip, _, m} -> m
          end
        end)

      bucket = map["k"]
      assert length(bucket) <= cap
      assert Enum.all?(bucket, fn {_t, h} -> is_integer(h) end)
    end
  end

  test "guard state is capped and evicts least-recent buckets first" do
    big = Map.new(1..10_001, fn i -> {"k#{i}", [{i, "x"}]} end)
    {:pass, capped} = Genswarms.Telegram.SpamGuard.eval(big, "fresh", "hi", 99_999, %{})

    assert map_size(capped) == 5_001
    assert Map.has_key?(capped, "fresh") and Map.has_key?(capped, "k10001")
    refute Map.has_key?(capped, "k1")
  end
end
