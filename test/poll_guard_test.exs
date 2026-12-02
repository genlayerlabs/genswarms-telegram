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

  defmodule NoCallClient do
    def request(method, _params, opts) do
      send(Keyword.fetch!(opts, :parent), {:telegram_called, method})
      {:ok, []}
    end
  end

  defp config(ref, extra) do
    Map.merge(
      %{
        bot_token: "t",
        bot_ref: ref,
        client: NoCallClient,
        client_opts: [parent: self()],
        poll_enabled: true
      },
      extra
    )
  end

  test "first direct poller starts; a second for the same bot fails before calling Telegram" do
    ref = ref()
    assert {:ok, state} = Ingress.init(config(ref, %{}))
    assert state.poll_lock
    assert_receive :poll

    assert {:stop, {:poll_locked, ^ref}} = Ingress.init(config(ref, %{}))
    refute_received {:telegram_called, _}
    PollGuard.release(state.poll_lock)
  end

  test "poll_guard: false bypasses the lock for custom poller setups" do
    ref = ref()
    {:ok, lock} = PollGuard.acquire(ref)
    assert {:ok, %{poll_lock: nil}} = Ingress.init(config(ref, %{poll_guard: false}))
    PollGuard.release(lock)
  end

  test "poll_enabled: false takes no lock and still accepts inject_update" do
    ref = ref()
    {:ok, lock} = PollGuard.acquire(ref)

    assert {:ok, state} =
             Ingress.init(config(ref, %{poll_enabled: false, inject_sources: [:test]}))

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
