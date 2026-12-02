defmodule Genswarms.Telegram.PollGuard do
  @moduledoc """
  Host-local singleton lock for direct `getUpdates` polling.

  `getUpdates` is single-consumer per bot token, so the ingress takes this
  lock before its first poll. The lock is a listening Unix-domain socket owned
  by the calling process: the OS closes it when that process exits, so a crash
  never leaves the lock held. A leftover socket file nobody listens on is stale
  and gets replaced. The path holds only a hash of the non-secret `bot_ref`.

  Host-local only: pollers on different machines are not detected (Telegram's
  409 `conflict_count` still reports those).
  """

  alias Genswarms.Telegram.BotRef

  @doc "Lock path for a bot ref (hashed; never contains a token)."
  def path(bot_ref) do
    # hashed so a long configured bot_ref stays under the ~104-byte socket path limit
    Path.join(
      System.tmp_dir!(),
      "genswarms-telegram-poll-#{BotRef.from_token(to_string(bot_ref))}.sock"
    )
  end

  @doc "Take the lock for `bot_ref`, owned by the calling process."
  def acquire(bot_ref), do: acquire(bot_ref, path(bot_ref), 1)

  defp acquire(bot_ref, path, retries) do
    case :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false]) do
      {:ok, socket} ->
        {:ok, {socket, path}}

      {:error, :eaddrinuse} when retries > 0 ->
        if stale?(path) do
          # ponytail: two processes clearing the same stale file at the exact same
          # moment can race; only reachable right after a crash, Telegram's 409 backstops it
          File.rm(path)
          acquire(bot_ref, path, retries - 1)
        else
          {:error, {:poll_locked, bot_ref}}
        end

      {:error, :eaddrinuse} ->
        {:error, {:poll_locked, bot_ref}}

      {:error, reason} ->
        {:error, {:poll_lock_failed, reason}}
    end
  end

  # Only a refused/missing connection proves nobody listens; anything else
  # (timeout, full backlog) counts as held — fail closed.
  defp stale?(path) do
    case :gen_tcp.connect({:local, path}, 0, [], 1_000) do
      {:ok, probe} ->
        :gen_tcp.close(probe)
        false

      {:error, reason} ->
        reason in [:econnrefused, :enoent]
    end
  end

  @doc "Release a lock returned by `acquire/1`."
  def release({socket, path}) do
    :gen_tcp.close(socket)
    File.rm(path)
    :ok
  end
end
