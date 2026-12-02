defmodule Genswarms.Telegram.PollGuard do
  @moduledoc """
  Host-local singleton lock for direct `getUpdates` polling.

  `getUpdates` is single-consumer per bot token, so the ingress takes this
  lock before its first poll. The lock is a listening Unix-domain socket owned
  by the calling process; it is freed when that process exits. The name holds
  only a hash of the lock key (the token's fingerprint, or `bot_ref`), never a
  raw token.

  On Linux the socket lives in the abstract namespace: no file, freed by the
  kernel on close, and a bind fails while another process holds it, so
  exclusion is guaranteed. Elsewhere (macOS dev hosts) it is a socket file in
  `/tmp` (fixed, never `TMPDIR`, so every process on the host agrees): a dead
  one is cleared by stale recovery, which keeps a narrow race when several
  pollers start at the same instant right after a crash.

  Host-local only: pollers on different machines are not detected (Telegram's
  409 `conflict_count` still reports those).
  """

  alias Genswarms.Telegram.BotRef

  @doc "Lock socket name for a key (hashed; never contains a token)."
  def path(key) do
    name = "genswarms-telegram-poll-#{BotRef.from_token(to_string(key))}.sock"

    # Identity is the key alone: never TMPDIR or other per-process env, or two
    # pollers with different environments would both get a lock.
    if match?({:unix, :linux}, :os.type()) do
      <<0>> <> name
    else
      # fixed host-wide dir (short, under the ~104-byte socket path limit);
      # :poll_lock_dir app env exists only so tests can break it
      Path.join(Application.get_env(:genswarms_telegram, :poll_lock_dir, "/tmp"), name)
    end
  end

  @doc "Take the lock for `bot_ref`, owned by the calling process."
  def acquire(bot_ref), do: acquire(bot_ref, path(bot_ref), 3)

  # bind/listen never replaces an existing name, so the only unlink is in
  # clear_stale/1 (socket files only), which deletes just a file it has moved
  # aside and proven dead.
  defp acquire(bot_ref, path, retries) do
    case :gen_tcp.listen(0, [:binary, ifaddr: {:local, path}, active: false]) do
      {:ok, socket} ->
        {:ok, {socket, path}}

      {:error, :eaddrinuse} when retries > 0 and binary_part(path, 0, 1) != <<0>> ->
        if stale?(path) and clear_stale(path) == :cleared do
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

  # Atomically move the file to a private name and re-probe it there, so a live
  # lock re-created in between is never deleted; one moved by mistake goes back
  # via a hard link, which never overwrites. Residual (non-Linux only): a poller
  # binding the path inside that window leaves the moved owner without a path.
  defp clear_stale(path) do
    moved = "#{path}.#{System.unique_integer([:positive])}"

    case File.rename(path, moved) do
      :ok ->
        if stale?(moved) do
          File.rm(moved)
          :cleared
        else
          File.ln(moved, path)
          File.rm(moved)
          :held
        end

      # another recoverer moved it first; retry the bind
      {:error, :enoent} ->
        :cleared

      {:error, _} ->
        :held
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

  @doc """
  Release a lock returned by `acquire/1`. Only closes the socket: a socket file
  may already belong to a replacement poller, so it is never unlinked here;
  the next `acquire/1` clears it as stale.
  """
  def release({socket, _path}) do
    :gen_tcp.close(socket)
    :ok
  end
end
