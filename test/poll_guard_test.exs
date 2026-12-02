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

  test "the lock frees when its owner dies, even with the socket file left behind" do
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
    assert File.exists?(PollGuard.path(ref))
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

defmodule Genswarms.Telegram.PollGuardFailOpenTest do
  # mutates TMPDIR, so not async
  use ExUnit.Case, async: false

  alias Genswarms.Telegram.Objects.Ingress

  setup do
    old = System.get_env("TMPDIR")
    long = Path.join(System.tmp_dir!(), String.duplicate("d", 120))
    File.mkdir_p!(long)

    on_exit(fn ->
      if old, do: System.put_env("TMPDIR", old), else: System.delete_env("TMPDIR")
      File.rm_rf(long)
    end)

    System.put_env("TMPDIR", long)
    :ok
  end

  test "a lock environment error (socket path too long) fails open and still polls" do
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
