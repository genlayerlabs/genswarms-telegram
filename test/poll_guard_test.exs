defmodule Genswarms.Telegram.PollGuardTest do
  use ExUnit.Case, async: true

  alias Genswarms.Telegram.Objects.Ingress
  alias Genswarms.Telegram.PollGuard

  defp ref, do: "bot-guard-#{System.unique_integer([:positive])}"

  test "acquire, duplicate acquire, release and reacquire" do
    ref = ref()
    assert {:ok, lock} = PollGuard.acquire(ref)
    assert {:error, {:poll_locked, ^ref}} = PollGuard.acquire(ref)
    assert :ok = PollGuard.release(lock)
    assert {:ok, lock} = PollGuard.acquire(ref)
    PollGuard.release(lock)
  end

  test "the lock frees when its owner dies (stale socket file off Linux)" do
    ref = ref()
    parent = self()

    owner =
      spawn(fn ->
        send(parent, PollGuard.acquire(ref))
        Process.sleep(:infinity)
      end)

    assert_receive {:ok, _}
    assert {:error, {:poll_locked, _}} = PollGuard.acquire(ref)
    Process.exit(owner, :kill)
    Process.sleep(50)
    assert {:ok, lock} = PollGuard.acquire(ref)
    PollGuard.release(lock)
  end

  test "lock paths never contain the raw bot token" do
    token = "123456:SECRET-token"
    path = PollGuard.path(Genswarms.Telegram.BotRef.from_token(token))
    refute path =~ token
    refute path =~ "SECRET"
  end

  defp token, do: "#{System.unique_integer([:positive])}:tok"
  defp key(token), do: Genswarms.Telegram.BotRef.from_token(token)

  defp config(token, extra \\ %{}) do
    Map.merge(%{bot_token: token, bot_ref: ref(), poll_enabled: true}, extra)
  end

  test "first direct poller starts; a second for the same token never schedules a poll" do
    token = token()
    assert {:ok, state} = Ingress.init(config(token))
    assert state.poll_lock
    assert_receive :poll

    assert {:error, {:poll_locked, _}} = Ingress.init(config(token))
    refute_receive :poll, 50

    # terminate/2 releases the lock, so a fresh poller can start
    assert :ok = Ingress.terminate(:shutdown, state)
    assert {:ok, state} = Ingress.init(config(token))
    Ingress.terminate(:shutdown, state)
  end

  test "the lock follows the token: same token with different bot_refs is refused" do
    token = token()
    {:ok, state} = Ingress.init(config(token, %{bot_ref: ref()}))
    assert {:error, {:poll_locked, _}} = Ingress.init(config(token, %{bot_ref: ref()}))
    Ingress.terminate(:shutdown, state)
  end

  test "different tokens sharing a bot_ref do not block each other" do
    ref = ref()
    {:ok, a} = Ingress.init(config(token(), %{bot_ref: ref}))
    {:ok, b} = Ingress.init(config(token(), %{bot_ref: ref}))
    assert a.poll_lock && b.poll_lock
    Ingress.terminate(:shutdown, a)
    Ingress.terminate(:shutdown, b)
  end

  test "the lock follows the token getUpdates uses, even when client_opts supplies it" do
    shared = token()
    cfg = fn -> config(token(), %{client_opts: [token: shared]}) end
    {:ok, state} = Ingress.init(cfg.())
    assert {:error, {:poll_locked, _}} = Ingress.init(cfg.())
    Ingress.terminate(:shutdown, state)
  end

  test "an old poller's release never frees the lock its replacement holds" do
    ref = ref()
    {:ok, {old_socket, _} = old} = PollGuard.acquire(ref)
    # restart gap: the old socket is closed before release/terminate finishes
    :gen_tcp.close(old_socket)
    {:ok, replacement} = PollGuard.acquire(ref)
    PollGuard.release(old)
    assert {:error, {:poll_locked, ^ref}} = PollGuard.acquire(ref)
    PollGuard.release(replacement)
  end

  # Guaranteed only with Linux abstract sockets; socket-file stale recovery
  # keeps a narrow documented race (see PollGuard moduledoc).
  unless match?({:unix, :linux}, :os.type()),
    do: @tag(skip: "socket-file stale recovery is best-effort off Linux")

  test "concurrent stale-lock recovery lets exactly one poller win" do
    for _ <- 1..20 do
      ref = ref()
      {:ok, {socket, _}} = PollGuard.acquire(ref)
      # leave a stale socket file behind
      :gen_tcp.close(socket)
      parent = self()

      owners =
        for _ <- 1..8 do
          spawn(fn ->
            send(parent, {:acquired, PollGuard.acquire(ref)})
            Process.sleep(:infinity)
          end)
        end

      results = for _ <- owners, do: assert_receive({:acquired, r}, 5_000) && r
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      Enum.each(owners, &Process.exit(&1, :kill))
    end
  end

  test "poll_guard: false bypasses the lock for custom poller setups" do
    token = token()
    {:ok, lock} = PollGuard.acquire(key(token))
    assert {:ok, %{poll_lock: nil}} = Ingress.init(config(token, %{poll_guard: false}))
    PollGuard.release(lock)
  end

  test "poll_enabled: false takes no lock and still accepts inject_update" do
    token = token()
    {:ok, lock} = PollGuard.acquire(key(token))

    assert {:ok, state} =
             Ingress.init(config(token, %{poll_enabled: false, inject_sources: [:test]}))

    assert state.poll_lock == nil

    update = %{"update_id" => 1, "message" => %{"chat" => %{"id" => -1}, "text" => "hi"}}

    assert {:reply, body, _} =
             Ingress.handle_message(
               :test,
               %{"action" => "inject_update", "update" => update},
               state
             )

    refute Jason.decode!(body)["error"] == ":unauthorized_inject"
    PollGuard.release(lock)
  end
end

defmodule Genswarms.Telegram.PollGuardEnvTest do
  # mutates TMPDIR and app env, so not async
  use ExUnit.Case, async: false

  alias Genswarms.Telegram.Objects.Ingress

  defp put_tmpdir(dir) do
    File.mkdir_p!(dir)
    System.put_env("TMPDIR", dir)
  end

  setup do
    old = System.get_env("TMPDIR")
    base = Path.join(System.tmp_dir!(), "gst-env-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      if old, do: System.put_env("TMPDIR", old), else: System.delete_env("TMPDIR")
      Application.delete_env(:genswarms_telegram, :poll_lock_dir)
      File.rm_rf(base)
    end)

    {:ok, base: base}
  end

  test "the lock ignores TMPDIR: same token under different TMPDIRs is refused", %{base: base} do
    config = %{bot_token: "#{System.unique_integer([:positive])}:t", poll_enabled: true}
    put_tmpdir(Path.join(base, "a"))
    {:ok, state} = Ingress.init(config)
    put_tmpdir(Path.join(base, "b"))
    assert {:error, {:poll_locked, _}} = Ingress.init(config)
    Ingress.terminate(:shutdown, state)
  end

  # Linux abstract sockets have no directory, so there is no environment
  # failure to provoke there.
  if match?({:unix, :linux}, :os.type()),
    do: @tag(skip: "abstract sockets have no lock directory to break")

  test "an unusable lock directory fails open and still polls", %{base: base} do
    Application.put_env(:genswarms_telegram, :poll_lock_dir, Path.join(base, "missing"))
    config = %{bot_token: "#{System.unique_integer([:positive])}:t", poll_enabled: true}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{poll_lock: nil}} = Ingress.init(config)
      end)

    assert log =~ "WITHOUT the singleton guard"
    assert_receive :poll
  end
end

defmodule Genswarms.Telegram.PollGuardNoTokenTest do
  # clears GENSWARMS_TELEGRAM_BOT_TOKEN, so not async
  use ExUnit.Case, async: false

  alias Genswarms.Telegram.Objects.Ingress

  test "with no token configured or in env, the lock falls back to bot_ref" do
    old = System.get_env("GENSWARMS_TELEGRAM_BOT_TOKEN")
    System.delete_env("GENSWARMS_TELEGRAM_BOT_TOKEN")
    on_exit(fn -> if old, do: System.put_env("GENSWARMS_TELEGRAM_BOT_TOKEN", old) end)

    ref = "bot-notoken-#{System.unique_integer([:positive])}"
    config = %{bot_ref: ref, poll_enabled: true}
    assert {:ok, state} = Ingress.init(config)
    assert state.token == nil
    assert {:error, {:poll_locked, ^ref}} = Ingress.init(config)
    Ingress.terminate(:shutdown, state)
  end
end
