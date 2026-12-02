defmodule Genswarms.Telegram.Objects.Ingress do
  @moduledoc """
  Telegram inbound GenSwarms object.
  """

  alias Genswarms.Telegram.{Adapter, Addressing, Client, ConversationId, Parser, Poller}
  alias Genswarms.Telegram.{BotRef, PollGuard}
  alias Genswarms.Telegram.SpamGuard
  require Logger

  def init(config \\ %{}) do
    state = new(config)
    guard? = state.poll_enabled and Map.get(config, :poll_guard, true)

    # Direct getUpdates polling is single-consumer per bot: refuse to start
    # when another local poller holds the lock. Any other lock error (bad tmp
    # dir, path too long) fails OPEN so an environment problem never stops
    # polling for existing deployments.
    case if(guard?, do: PollGuard.acquire(poll_lock_key(state)), else: {:ok, nil}) do
      {:error, {:poll_locked, _} = reason} ->
        Logger.error("telegram ingress: not polling, #{inspect(reason)}")
        {:error, reason}

      {:error, reason} ->
        Logger.error(
          "telegram ingress: poll lock unavailable (#{inspect(reason)}); " <>
            "polling WITHOUT the singleton guard"
        )

        start_polling(state)

      {:ok, lock} ->
        start_polling(%{state | poll_lock: lock})
    end
  end

  defp start_polling(state) do
    if state.poll_enabled, do: Process.send_after(self(), :poll, 0)
    {:ok, state}
  end

  # Key on the fingerprint of the token getUpdates will actually use (client_opts
  # may override the configured one); bot_ref only when no token resolves.
  defp poll_lock_key(state) do
    token = Keyword.get(client_opts(state), :token)
    if is_binary(token) and token != "", do: BotRef.from_token(token), else: state.bot_ref
  end

  def terminate(_reason, %{poll_lock: lock}) when lock != nil, do: PollGuard.release(lock)
  def terminate(_reason, _state), do: :ok

  def new(config \\ %{}) do
    token = Genswarms.Telegram.BotRef.resolve_token(config)
    bot_ref = Map.get(config, :bot_ref) || Genswarms.Telegram.BotRef.from_token(token)

    inbound_effects =
      Map.get(config, :inbound_effects, Genswarms.Telegram.InboundEffects.Noop)

    %{
      bot_ref: bot_ref,
      token: token,
      client: Map.get(config, :client, Genswarms.Telegram.Client.Curl),
      client_opts: Map.get(config, :client_opts, []),
      bot_username:
        Map.get(config, :bot_username) || System.get_env("GENSWARMS_TELEGRAM_BOT_USERNAME"),
      fail_open_without_username?: Map.get(config, :fail_open_without_username?, false),
      store: Map.get(config, :store, Genswarms.Telegram.Store.File),
      context_store: Map.get(config, :context_store, Genswarms.Telegram.Context.MemoryMd),
      identity_sink: Map.get(config, :identity_sink, Genswarms.Telegram.IdentitySink.Noop),
      command_router: Map.get(config, :command_router, Genswarms.Telegram.CommandRouter.Basic),
      inbound_effects: inbound_effects,
      inbound_effects_state: init_inbound_effects(inbound_effects),
      session_runtime:
        Map.get(config, :session_runtime, Genswarms.Telegram.SessionRuntime.Default),
      session_opts: Map.get(config, :session_opts, %{}),
      sender: Map.get(config, :sender, :telegram_sender),
      binding_authority: Map.get(config, :binding_authority, :telegram_ingress),
      binding_sinks: Map.get(config, :binding_sinks, [:telegram_sender]),
      memory_policy: Map.get(config, :memory_policy, :none),
      # Trust gates for the privileged object-to-object actions (0.5.0).
      # Engine-stamped senders only; compare as strings (config may hold
      # atoms, the engine's `from` arrives as either). Anything but a
      # non-empty list DISABLES the action — default off, fail closed:
      #   wake_sources   → agent_wake (operator speaks THROUGH the agent)
      #   inject_sources → inject_update (synthetic updates re-enter the
      #     full pipeline as if polled — an open edge here is user forgery)
      wake_sources: normalize_sources(Map.get(config, :wake_sources)),
      inject_sources: normalize_sources(Map.get(config, :inject_sources)),
      poll_enabled: Map.get(config, :poll_enabled, false),
      poll_interval_ms: Map.get(config, :poll_interval_ms, 1_500),
      poll_timeout_s: Map.get(config, :poll_timeout_s, 25),
      # backpressure: at most this many NEW conversations (each = one agent
      # spawn) opened per poll; the rest stay queued in Telegram for next cycle
      max_new_sessions_per_poll: Map.get(config, :max_new_sessions_per_poll, 8),
      thread_mode: Parser.thread_mode!(Map.get(config, :thread_mode)),
      poll_ref: nil,
      poll_pid: nil,
      poll_lock: nil,
      poll_failures: 0,
      last_poll_ok_ms: nil,
      conflict_count: 0,
      last_error: nil,
      poll_health_sink: Map.get(config, :poll_health_sink),
      callback_namespace:
        Genswarms.Telegram.CallbackNamespace.normalize(Map.get(config, :callback_namespace)),
      allowed_updates:
        Map.get(config, :allowed_updates, [
          "message",
          "channel_post",
          "callback_query",
          "my_chat_member"
        ]),
      # Opt-in spam guard (#11), checked after addressing, before session
      # spawn. nil/false = off; true/map = built-in SpamGuard limits;
      # fn event -> :pass | {:skip, reason} = host policy.
      spam_guard: spam_guard_config(Map.get(config, :spam_guard)),
      spam_buckets: %{},
      routed: [],
      replies: []
    }
  end

  def interface, do: %{actions: ~w(inject_update status set_commands agent_wake)}

  def handle_message(from, message, state) do
    case decode(message) do
      {:ok, msg} ->
        case dispatch(msg, from, state) do
          {:ok, reply, state} ->
            {:reply, Jason.encode!(reply), state}

          {:send, to, payload, state} ->
            {:send, to, payload, state}

          {:send_many, messages, state} ->
            {:send_many, messages, state}

          {:error, reason, state} ->
            {:reply, Jason.encode!(%{ok: false, error: inspect(reason)}), state}
        end

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  # A latched poll_ref only dedupes ticks while its task is genuinely alive.
  # If the handler state was ever reverted by crash containment (ObjectServer
  # keeps the PRE-call state on a raise during send-many fan-out), the ref can
  # outlive its finished task — and since re-arming happens only in the result
  # and :DOWN paths, dropping the tick here would kill polling forever: a dead
  # poller inside a live object (seen in production, 2026-08-21). Reap and repoll.
  def handle_info(:poll, %{poll_ref: ref} = state) when is_reference(ref) do
    pid = Map.get(state, :poll_pid)

    if is_pid(pid) and Process.alive?(pid) do
      {:noreply, state}
    else
      Logger.warning("telegram ingress poll ref was stale (task gone); reaping and repolling")
      state |> demonitor_poll() |> start_poll()
    end
  end

  def handle_info(:poll, state), do: start_poll(state)

  def handle_info({:telegram_poll_result, result}, state) do
    state = demonitor_poll(state)

    # The poll loop must be indestructible. Handling updates can spawn agents
    # (add_agent), and under load that GenServer.call can time out — a :exit that
    # unwinds the whole reduce. If it escaped here, `schedule_poll` below would
    # never run and the ingress would stop polling Telegram entirely: a silent
    # outage (observed in prod — the object survives via crash containment but
    # the poll timer, which was about to be re-armed, is lost). Contain it,
    # count it as a failure, and always re-arm.
    {state, messages} =
      try do
        handle_poll_result(result, state)
      catch
        kind, reason ->
          failures = state.poll_failures + 1

          Logger.error(
            "telegram ingress poll handling crashed (#{failures} in a row): " <>
              "#{inspect(kind)} #{inspect(reason)}"
          )

          {%{state | poll_failures: failures}
           |> Map.put(:last_error, poll_error_text({kind, reason}, state)), []}
      end

    notify_health_sink(state)
    schedule_poll(state)

    case messages do
      [] -> {:noreply, state}
      messages -> {:send_many, messages, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{poll_ref: ref} = state) do
    failures = state.poll_failures + 1

    Logger.warning(
      "telegram ingress poll task died before result (#{failures} in a row): #{inspect(reason)}"
    )

    state =
      %{state | poll_ref: nil, poll_pid: nil, poll_failures: failures}
      |> Map.put(:last_error, poll_error_text(reason, state))

    schedule_poll(state)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp start_poll(state) do
    parent = self()
    opts = poll_opts(state)

    {:ok, pid} =
      Task.start(fn ->
        send(
          parent,
          {:telegram_poll_result,
           Poller.fetch_updates(state.client, state.store, state.bot_ref, opts)}
        )
      end)

    {:noreply, %{state | poll_ref: Process.monitor(pid), poll_pid: pid}}
  end

  defp dispatch(%{"action" => "status"}, _from, state) do
    {:ok,
     %{
       ok: true,
       bot_ref: state.bot_ref,
       poll_enabled: state.poll_enabled,
       last_error: Map.get(state, :last_error),
       routed: length(state.routed),
       last_poll_ok_ms: state.last_poll_ok_ms,
       conflict_count: state.conflict_count,
       poll_failures: state.poll_failures
     }, state}
  end

  defp dispatch(%{"action" => "set_commands"}, _from, state) do
    set_commands(state)
  end

  # 0.5.0 BREAKING: inject_update is from-gated (default: nobody). A synthetic
  # update re-enters the full pipeline as if Telegram delivered it — before
  # this gate ANY roster-edged neighbor (including an LLM-run object) could
  # forge a user message. Consumers must list their legitimate injectors
  # (e.g. a burst drainer replaying queued turns) in `inject_sources`.
  defp dispatch(%{"action" => "inject_update", "update" => update}, from, state) do
    if authorized_source?(from, state.inject_sources) do
      handle_update(update, state)
    else
      Logger.warning("telegram ingress: inject_update from unauthorized #{inspect(from)} dropped")

      {:error, :unauthorized_inject, state}
    end
  end

  # agent_wake (0.5.0): the operator speaks THROUGH the cid's own agent — the
  # prompt is delivered into the session as an OPERATOR event (transcript role
  # :operator, never :user), enveloped so the agent knows the user did not
  # write it and that silence is a valid outcome. Admission is the session
  # runtime's job (`ensure_session` may refuse — {:skip, reason} surfaces in
  # the ack as `skipped`); the reply, if any, rides the normal bound-slot →
  # sender path. No new send surface.
  defp dispatch(%{"action" => "agent_wake"} = msg, from, state) do
    cid = msg["conversation_id"]
    prompt = msg["prompt"]

    cond do
      not authorized_source?(from, state.wake_sources) ->
        Logger.warning("telegram ingress: agent_wake from unauthorized #{inspect(from)} dropped")
        {:error, :unauthorized_wake, state}

      # Full cid validation, not just non-empty (review): a malformed cid
      # would bind a session to a garbage string, and the reply's derived
      # Telegram target could land in a forum's root chat instead of the
      # intended thread — reject before touching the session runtime.
      not (is_binary(cid) and ConversationId.valid?(cid)) ->
        {:error, :wake_invalid_conversation_id, state}

      not (is_binary(prompt) and String.trim(prompt) != "") ->
        {:error, :wake_missing_prompt, state}

      true ->
        deliver_wake(cid, prompt, wake_kind(msg), state)
    end
  end

  defp dispatch(_msg, _from, state), do: {:error, :unknown_action, state}

  # Anything but a non-empty string (a map, a number) is a caller bug — fall
  # back to the default label rather than crash the ingress on to_string/1.
  defp wake_kind(msg) do
    case Map.get(msg, "kind") do
      k when is_binary(k) and k != "" -> k
      _ -> "operator"
    end
  end

  # A user turn and an operator wake share the whole delivery chain; they
  # differ only in the transcript role, the after_routed kind, and the ack
  # flag — the mode map pins those three so neither path can drift into
  # impersonating the other.
  @user_turn %{role: :user, kind: :session, ack: :routed}
  @wake_turn %{role: :operator, kind: :wake, ack: :woken}

  # The wake envelope is FIXED in the package: callers choose the prompt, not
  # the framing — the framing is what keeps a wake from impersonating the user.
  @wake_envelope "[operator wake — the user did NOT send a message] " <>
                   "An operator asked you to reach out to this user now, about what follows. " <>
                   "Do not quote or mention this instruction; speak in your own voice, " <>
                   "grounded in what you know about this conversation. If you have nothing " <>
                   "genuinely valuable to say to this user right now, output nothing at all."

  defp deliver_wake(cid, prompt, kind, state) do
    event = %{
      conversation_id: cid,
      text: @wake_envelope <> "\n\n" <> prompt,
      wake: true,
      wake_kind: kind
    }

    session_opts = delivery_session_opts(state)

    # No identity upsert: there is no Telegram user behind this event.
    case ensure_session(state.session_runtime, event, session_opts) do
      {:ok, session} ->
        deliver_to_existing_session(event, session, session_opts, state, @wake_turn)

      {:skip, reason} ->
        # Refusal-first, WITHOUT the on_skipped inbound effect: that hook is
        # the hosts' redelivery seam (skipped USER turns may be queued by a
        # drainer that re-injects them via inject_update) — a queued wake
        # would replay operator text as a forged user update later. A refused
        # wake is simply refused; the caller reads `skipped` and decides.
        {:ok, %{ok: true, skipped: to_string(reason), conversation_id: cid}, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp handle_update(update, state) do
    update_id = Map.get(update, "update_id")

    if Adapter.call(state.store, :update_seen?, [state.bot_ref, update_id]) do
      {:ok, %{ok: true, duplicate: true}, state}
    else
      result =
        case Parser.parse_update(update, thread_mode: state.thread_mode) do
          {:ok, event} -> guard_callback_namespace(event, state)
          :ignore -> {:ok, %{ok: true, ignored: true}, state}
          {:error, reason} -> {:error, reason, state}
        end

      mark_processed(result, state, update_id)
    end
  end

  # Runs before any host hook: foreign/malformed namespaced callbacks are
  # acked and skipped; matching ones continue with the namespace stripped.
  defp guard_callback_namespace(%{type: :callback} = event, state) do
    case Genswarms.Telegram.CallbackNamespace.classify(
           Map.get(event, :data),
           state.callback_namespace
         ) do
      {:ok, data} ->
        handle_event_with_effects(Map.put(event, :data, data), state)

      bad ->
        _ =
          Client.answer_callback_query(
            state.client,
            %{callback_query_id: event.callback_query_id},
            client_opts(state)
          )

        skip_event(event, "#{bad}_callback_namespace", state)
    end
  end

  defp guard_callback_namespace(event, state), do: handle_event_with_effects(event, state)

  defp handle_event_with_effects(event, state) do
    meta = ingress_meta(state)

    if Adapter.exported?(state.inbound_effects, :before_route, 3) do
      case Adapter.call(state.inbound_effects, :before_route, [
             event,
             meta,
             state.inbound_effects_state
           ]) do
        {:cont, event, effects_state} ->
          handle_event(event, %{state | inbound_effects_state: effects_state})

        {:drop, reason, effects_state} ->
          skip_event(event, reason, %{state | inbound_effects_state: effects_state})

        {:send, to, payload, effects_state} ->
          {:send, to, encode_payload(payload), %{state | inbound_effects_state: effects_state}}

        {:send_many, messages, effects_state} ->
          {:send_many, encode_messages(messages), %{state | inbound_effects_state: effects_state}}
      end
    else
      handle_event(event, state)
    end
  end

  defp handle_event(%{type: :member, conversation_id: cid, reachable?: true} = event, state) do
    with :ok <- Adapter.call(state.identity_sink, :mark_reachable, [state.bot_ref, cid, event]) do
      {:ok, %{ok: true, member: true}, state}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp handle_event(%{type: :member, conversation_id: cid, reachable?: false} = event, state) do
    with :ok <- Adapter.call(state.identity_sink, :mark_unreachable, [state.bot_ref, cid, event]) do
      {:ok, %{ok: true, member: true}, state}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp handle_event(%{type: :callback, callback_query_id: id} = event, state) do
    _ = Client.answer_callback_query(state.client, %{callback_query_id: id}, client_opts(state))
    _ = maybe_upsert_identity(state, event)
    route_command(:callback, event, state)
  end

  defp handle_event(%{type: :non_text} = event, state) do
    meta = ingress_meta(state)

    result =
      if Adapter.exported?(state.inbound_effects, :on_non_text, 3) do
        Adapter.call(state.inbound_effects, :on_non_text, [
          event,
          meta,
          state.inbound_effects_state
        ])
      else
        {:ok, state.inbound_effects_state}
      end

    case result do
      {:ok, effects_state} ->
        {:ok, %{ok: true, non_text: true, conversation_id: event.conversation_id},
         %{state | inbound_effects_state: effects_state}}

      {:send, to, payload, effects_state} ->
        {:send, to, encode_payload(payload), %{state | inbound_effects_state: effects_state}}

      {:send_many, messages, effects_state} ->
        {:send_many, encode_messages(messages), %{state | inbound_effects_state: effects_state}}
    end
  end

  defp handle_event(%{type: :text} = event, state) do
    if command_event?(event) do
      handle_command_event(event, state)
    else
      handle_text_event(event, state)
    end
  end

  defp handle_command_event(event, state) do
    if Addressing.command_addressed?(event.text, state.bot_username || discover_username(state)) do
      _ = maybe_upsert_identity(state, event)
      route_command(:command, event, state)
    else
      skip_event(event, "not_addressed", state)
    end
  end

  defp handle_text_event(event, state) do
    if addressed?(event, state) do
      case spam_check(event, state) do
        {:pass, checked} ->
          # a failed delivery is retried next poll: don't count it twice
          case deliver_to_session(event, checked) do
            {:error, reason, st} -> {:error, reason, %{st | spam_buckets: state.spam_buckets}}
            result -> result
          end

        {:skip, reason, state} ->
          skip_event(event, reason, state)
      end
    else
      skip_event(event, "not_addressed", state)
    end
  end

  defp spam_guard_config(guard) when guard in [nil, false], do: nil
  defp spam_guard_config(true), do: SpamGuard.config(%{})
  defp spam_guard_config(fun) when is_function(fun, 1), do: fun
  defp spam_guard_config(opts) when is_map(opts), do: validate_spam_guard!(opts)

  defp spam_guard_config(opts) when is_list(opts) do
    if Keyword.keyword?(opts), do: validate_spam_guard!(opts), else: invalid_spam_guard!(opts)
  end

  defp spam_guard_config(other), do: invalid_spam_guard!(other)

  defp validate_spam_guard!(opts) do
    cfg = SpamGuard.config(opts)
    limits = [cfg.window, cfg.max_per_min, cfg.max_repeat, cfg.max_chars]
    # ponytail: 1000 caps per-key bucket size; raise if a host needs more
    counts_bounded? = cfg.max_per_min <= 1_000 and cfg.max_repeat <= 1_000

    if is_boolean(cfg.enabled) and Enum.all?(limits, &(is_integer(&1) and &1 >= 0)) and
         counts_bounded?,
       do: cfg,
       else: invalid_spam_guard!(opts)
  end

  defp invalid_spam_guard!(value) do
    raise ArgumentError,
          "spam_guard must be nil, a boolean, a 1-arity fun, or a map/keyword list with " <>
            "non-negative integer limits (max_per_min/max_repeat <= 1000) and boolean enabled, got: " <>
            inspect(value)
  end

  defp spam_check(event, state) do
    case Map.get(state, :spam_guard) do
      nil ->
        {:pass, state}

      fun when is_function(fun, 1) ->
        case safe_host_guard(fun, event) do
          {:skip, reason} when is_binary(reason) or is_atom(reason) ->
            {:skip, reason, state}

          :pass ->
            {:pass, state}

          other ->
            Logger.error("spam_guard callback returned #{inspect(other)}, passing")
            {:pass, state}
        end

      cfg ->
        key = {event.chat_id, get_in(event, [:identity, :user_id])}
        now = System.system_time(:second)

        case SpamGuard.eval(Map.get(state, :spam_buckets, %{}), key, event.text, now, cfg) do
          {:pass, buckets} -> {:pass, Map.put(state, :spam_buckets, buckets)}
          {:skip, reason, buckets} -> {:skip, reason, Map.put(state, :spam_buckets, buckets)}
        end
    end
  end

  # A broken host policy must not drop the user's message: log and pass.
  defp safe_host_guard(fun, event) do
    fun.(event)
  rescue
    e ->
      Logger.error("spam_guard callback raised: " <> Exception.message(e))
      :pass
  catch
    kind, reason ->
      Logger.error("spam_guard callback #{kind}: #{inspect(reason)}")
      :pass
  end

  defp command_event?(event),
    do: Addressing.command_target(Map.get(event, :text, "")) != :not_command

  defp route_command(kind, event, state) do
    result =
      case kind do
        :command -> Adapter.call(state.command_router, :handle_command, [event, state])
        :callback -> Adapter.call(state.command_router, :handle_callback, [event, state])
      end

    case result do
      {:reply, text} ->
        state =
          maybe_after_routed(state, event, %{kind: kind, conversation_id: event.conversation_id})

        send_command_reply(event, text, state)

      {:send, to, payload} ->
        state =
          maybe_after_routed(state, event, %{
            kind: kind,
            target: to,
            conversation_id: event.conversation_id
          })

        {:send, to, encode_payload(payload), state}

      {:send_many, messages} ->
        state =
          maybe_after_routed(state, event, %{
            kind: kind,
            targets: Enum.map(messages, fn {to, _payload} -> to end),
            conversation_id: event.conversation_id
          })

        {:send_many, encode_messages(messages), state}

      :ok ->
        state =
          maybe_after_routed(state, event, %{kind: kind, conversation_id: event.conversation_id})

        {:ok, %{ok: true, command: true, conversation_id: event.conversation_id}, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # The per-delivery session opts every path shares (user turns AND wakes).
  defp delivery_session_opts(state) do
    Map.merge(state.session_opts, %{
      bot_ref: state.bot_ref,
      binding_authority: state.binding_authority,
      binding_sinks: state.binding_sinks
    })
  end

  defp deliver_to_session(event, state) do
    session_opts = delivery_session_opts(state)

    with :ok <- maybe_upsert_identity(state, event) do
      case ensure_session(state.session_runtime, event, session_opts) do
        {:ok, session} ->
          deliver_to_existing_session(event, session, session_opts, state)

        {:skip, reason} ->
          skip_event(event, reason, state)

        {:error, reason} ->
          {:error, reason, state}
      end
    else
      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp deliver_to_existing_session(event, session, session_opts, state, mode \\ @user_turn) do
    with :ok <-
           maybe_init_context(state, event.conversation_id, session[:workspace]),
         :ok <-
           bind_session(
             state.session_runtime,
             session,
             event.conversation_id,
             state.binding_sinks,
             Map.put(session_opts, :reply_to_message_id, inbound_message_id(event))
           ),
         context <- maybe_before_turn(state, event.conversation_id, event.text),
         :ok <-
           deliver_to_runtime(
             state.session_runtime,
             session,
             # `role` (0.5.0) rides the turn so runtimes that OWN a transcript
             # can record it honestly — the context-store after_turn below is
             # not enough (hosts running memory_policy :none never see it,
             # and a transcript-owning deliver_turn appends its own rows).
             # Absent/`:user` = the pre-0.5.0 contract; `:operator` = wake.
             %{
               conversation_id: event.conversation_id,
               text: event.text,
               event: event,
               context: context,
               role: mode.role
             },
             session_opts
           ),
         :ok <-
           maybe_after_turn(state, event.conversation_id, mode.role, event.text) do
      state =
        maybe_after_routed(state, event, %{
          kind: mode.kind,
          session: session,
          conversation_id: event.conversation_id
        })

      state = count_new_session(state, session)
      state = %{state | routed: [%{event: event, session: session} | state.routed]}

      {:ok, %{ok: true, conversation_id: event.conversation_id} |> Map.put(mode.ack, true), state}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  # The user's message the turn's reply threads to; callbacks point at the
  # bot's own message and wakes have none.
  defp inbound_message_id(%{type: :callback}), do: nil
  defp inbound_message_id(event), do: Map.get(event, :message_id)

  # Only a freshly-spawned session (a brand-new conversation) counts against the
  # per-poll cap; reusing a warm pool slot is cheap and shouldn't be throttled.
  defp count_new_session(state, session) do
    if session_fresh?(session) do
      Map.update(state, :new_sessions_this_poll, 1, &(&1 + 1))
    else
      state
    end
  end

  defp session_fresh?(session) when is_map(session), do: Map.get(session, :fresh?, false) == true
  defp session_fresh?(_), do: false

  defp handle_poll_result({:ok, updates, _next_offset}, state) do
    {state, messages, offset, status} = process_polled_updates(updates, state)

    if is_integer(offset),
      do: Adapter.call(state.store, :write_offset, [state.bot_ref, offset])

    # A skipped crash still counts as a failed poll. The offset moved, so the
    # queue is not stuck — but `poll_failures` is the health signal the host
    # reads through `notify_health_sink/1`, and silently absorbing crashes here
    # would zero the one counter that makes this class of fault visible.
    status =
      if Map.get(state, :crashed_updates, 0) > 0, do: {:error, :update_crashed}, else: status

    state =
      if status == :ok do
        %{state | poll_failures: 0, last_poll_ok_ms: System.system_time(:millisecond)}
        |> Map.put(:last_error, nil)
      else
        %{state | poll_failures: state.poll_failures + 1}
        |> Map.put(:last_error, poll_error_text(status, state))
      end

    {state, messages}
  end

  defp handle_poll_result({:error, reason} = result, state) do
    failures = state.poll_failures + 1
    log_poll_error(failures, result)

    conflict_count =
      if match?({:failed, 409, _}, reason),
        do: state.conflict_count + 1,
        else: state.conflict_count

    {%{state | poll_failures: failures, conflict_count: conflict_count}
     |> Map.put(:last_error, poll_error_text(reason, state)), []}
  end

  defp process_polled_updates(updates, state) do
    start_offset = Adapter.call(state.store, :read_offset, [state.bot_ref])
    cap = Map.get(state, :max_new_sessions_per_poll, 8)
    state = state |> Map.put(:new_sessions_this_poll, 0) |> Map.put(:crashed_updates, 0)

    Enum.reduce_while(updates, {state, [], start_offset, :ok}, fn update,
                                                                  {acc, messages, offset, _status} ->
      case safe_handle_update(update, acc) do
        {:ok, _reply, next} ->
          cont_or_halt(next, {next, messages, next_update_offset(update, offset), :ok}, cap)

        {:send, to, payload, next} ->
          cont_or_halt(
            next,
            {next, messages ++ [{:send, to, payload}], next_update_offset(update, offset), :ok},
            cap
          )

        {:send_many, new_messages, next} ->
          cont_or_halt(
            next,
            {next, messages ++ new_messages, next_update_offset(update, offset), :ok},
            cap
          )

        {:error, reason, next} ->
          {:halt, {next, messages, offset, {:error, reason}}}
      end
    end)
  end

  # Backpressure queue. Each brand-new conversation costs an agent spawn
  # (add_agent), which is the expensive, saturating operation. Cap how many NEW
  # sessions one poll opens; once the cap is hit, stop advancing the offset — the
  # remaining updates stay queued in Telegram and come back on the next poll.
  # A burst of hundreds thus drains a few per cycle instead of stampeding the
  # SwarmManager, and once the load falls the backlog clears on its own. Updates
  # for EXISTING sessions don't count against the cap (they're cheap).
  defp cont_or_halt(state, acc, cap) do
    if Map.get(state, :new_sessions_this_poll, 0) >= cap do
      {:halt, acc}
    else
      {:cont, acc}
    end
  end

  # A CRASHING UPDATE MUST NOT BLOCK THE QUEUE FOREVER.
  #
  # `handle_update/2` can raise or exit — it spawns agents and calls into host
  # code, and a `GenServer.call` to an agent that has just died exits `:noproc`.
  # Uncaught, that unwinds this whole reduce, so `handle_poll_result/2` never
  # reaches its `write_offset` and the offset accumulated by every update
  # already processed in this batch is lost too. The caller contains the crash
  # and re-arms the timer, so the same batch is fetched again, crashes again,
  # and the bot goes deaf behind one bad update — observed in production for
  # ten hours across every group (763 consecutive crashes, one every ~48s).
  #
  # Contain it per update and ADVANCE PAST IT. Dropping one update loudly is
  # strictly better than never delivering any update again: an update whose
  # handling crashes deterministically will crash on every redelivery, so
  # retrying it forever cannot succeed and costs the whole queue behind it.
  # A handled `{:error, _}` still halts and retries as before — only a crash,
  # which was previously unrecoverable, is skipped.
  defp safe_handle_update(update, acc) do
    handle_update(update, acc)
  catch
    kind, reason ->
      Logger.error(
        "telegram ingress: update #{inspect(Map.get(update, "update_id"))} crashed, " <>
          "skipping it to keep the queue moving: #{inspect(kind)} #{inspect(reason)}"
      )

      {:ok, nil, Map.update(acc, :crashed_updates, 1, &(&1 + 1))}
  end

  defp next_update_offset(%{"update_id" => update_id}, offset) when is_integer(update_id),
    do: max(offset, update_id + 1)

  defp next_update_offset(_update, offset), do: offset

  defp mark_processed({:error, _reason, _state} = result, _current_state, _update_id), do: result
  defp mark_processed(result, _state, update_id) when not is_integer(update_id), do: result

  defp mark_processed(result, state, update_id) do
    case Adapter.call(state.store, :mark_update_seen, [state.bot_ref, update_id]) do
      :new -> result
      :duplicate -> result
      {:error, reason} -> replace_result_with_error(result, reason)
    end
  end

  defp replace_result_with_error({:ok, _reply, state}, reason), do: {:error, reason, state}

  defp replace_result_with_error({:send, _to, _payload, state}, reason),
    do: {:error, reason, state}

  defp replace_result_with_error({:send_many, _messages, state}, reason),
    do: {:error, reason, state}

  # Fires after EVERY poll result fold (success and error branches alike) so an
  # injected observer sees a steady heartbeat, not just failure spikes. Total:
  # a raising/throwing/exiting sink must never break the poll loop — the sink
  # is host-supplied and this package has no way to vet it ahead of time.
  defp notify_health_sink(%{poll_health_sink: nil}), do: :ok

  defp notify_health_sink(state) do
    health = %{
      last_poll_ok_ms: state.last_poll_ok_ms,
      conflict_count: state.conflict_count,
      poll_failures: state.poll_failures,
      at_ms: System.system_time(:millisecond)
    }

    try do
      state.poll_health_sink.(health)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  # `status` answers any caller, and poll crash reasons carry the call args
  # (client_opts holds the bot token). Redact before truncating so a cut can
  # never leave a partial token behind.
  defp poll_error_text(reason, state) do
    text = inspect(reason, limit: 50, printable_limit: :infinity)

    [Map.get(state, :token), Keyword.get(Map.get(state, :client_opts, []), :token)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.reduce(text, &String.replace(&2, &1, "[REDACTED]"))
    |> String.slice(0, 500)
  end

  defp log_poll_error(failures, {:error, reason}) do
    Logger.warning("telegram ingress poll error (#{failures} in a row): #{inspect(reason)}")
  end

  defp send_command_reply(event, text, state) do
    payload = %{action: "send", conversation_id: event.conversation_id, text: text}

    state = %{
      state
      | replies: [
          %{
            conversation_id: event.conversation_id,
            text: text,
            target: state.sender,
            routed: true
          }
          | state.replies
        ]
    }

    {:send, state.sender, encode_payload(payload), state}
  end

  defp maybe_init_context(state, conversation_id, workspace) do
    if context_enabled?(state, conversation_id) do
      Adapter.call(state.context_store, :init_session, [
        state.bot_ref,
        conversation_id,
        %{workspace: workspace}
      ])
    else
      :ok
    end
  end

  defp maybe_before_turn(state, conversation_id, text) do
    if context_enabled?(state, conversation_id) do
      Adapter.call(state.context_store, :before_turn, [state.bot_ref, conversation_id, text, %{}])
    else
      ""
    end
  end

  defp maybe_after_turn(state, conversation_id, role, text) do
    if context_enabled?(state, conversation_id) do
      Adapter.call(state.context_store, :after_turn, [
        state.bot_ref,
        conversation_id,
        role,
        text,
        %{}
      ])
    else
      :ok
    end
  end

  defp context_enabled?(state, conversation_id) do
    case state.memory_policy do
      :all -> true
      :none -> false
      :dm_only -> ConversationId.dm?(conversation_id)
      fun when is_function(fun, 1) -> fun.(conversation_id)
      fun when is_function(fun, 2) -> fun.(conversation_id, state)
      _ -> false
    end
  end

  defp bind_session(runtime, session, conversation_id, sinks, opts) do
    if Adapter.exported?(runtime, :bind_session, 4) do
      Adapter.call(runtime, :bind_session, [session, conversation_id, sinks, opts])
    else
      :ok
    end
  end

  defp ensure_session(runtime, event, opts) do
    if Adapter.exported?(runtime, :ensure_session, 3) do
      Adapter.call(runtime, :ensure_session, [event.conversation_id, event, opts])
    else
      Adapter.call(runtime, :ensure_session, [event.conversation_id, opts])
    end
  end

  defp deliver_to_runtime(runtime, session, turn, opts) do
    cond do
      Adapter.exported?(runtime, :deliver_turn, 3) ->
        Adapter.call(runtime, :deliver_turn, [session, turn, opts])

      Adapter.exported?(runtime, :deliver_to_session, 3) ->
        prefix = if String.trim(to_string(turn.context)) == "", do: "", else: turn.context <> "\n"
        Adapter.call(runtime, :deliver_to_session, [session, prefix <> turn.text, opts])

      true ->
        {:error, :no_session_delivery_callback}
    end
  end

  defp maybe_upsert_identity(state, event) do
    Adapter.call(state.identity_sink, :upsert_identity, [
      state.bot_ref,
      event.conversation_id,
      Map.get(event, :identity, %{})
    ])
  end

  defp maybe_after_routed(state, event, route) do
    if Adapter.exported?(state.inbound_effects, :after_routed, 4) do
      case Adapter.call(state.inbound_effects, :after_routed, [
             event,
             route,
             ingress_meta(state),
             state.inbound_effects_state
           ]) do
        {:ok, effects_state} -> %{state | inbound_effects_state: effects_state}
        _ -> state
      end
    else
      state
    end
  end

  defp skip_event(event, reason, state) do
    state =
      if Adapter.exported?(state.inbound_effects, :on_skipped, 4) do
        case Adapter.call(state.inbound_effects, :on_skipped, [
               event,
               reason,
               ingress_meta(state),
               state.inbound_effects_state
             ]) do
          {:ok, effects_state} -> %{state | inbound_effects_state: effects_state}
          _ -> state
        end
      else
        state
      end

    {:ok,
     %{ok: true, skipped: to_string(reason), conversation_id: Map.get(event, :conversation_id)},
     state}
  end

  defp init_inbound_effects(adapter) do
    if Adapter.exported?(adapter, :init, 1) do
      case Adapter.call(adapter, :init, [Adapter.opts(adapter)]) do
        {:ok, state} -> state
        state -> state
      end
    else
      %{}
    end
  end

  defp ingress_meta(state) do
    %{
      bot_ref: state.bot_ref,
      bot_username: state.bot_username,
      sender: state.sender,
      binding_authority: state.binding_authority
    }
  end

  defp encode_messages(messages),
    do: Enum.map(messages, fn {to, payload} -> {to, encode_payload(payload)} end)

  defp encode_payload(payload) when is_binary(payload), do: payload
  defp encode_payload(payload) when is_map(payload), do: Jason.encode!(payload)

  defp set_commands(state) do
    if Adapter.exported?(state.command_router, :command_menu, 2) do
      with {:ok, dm} <- set_command_scope(state, :dm, "all_private_chats"),
           {:ok, group} <- set_command_scope(state, :group, "all_group_chats"),
           {:ok, scoped} <- set_scoped_menus(state) do
        {:ok, %{ok: true, command_menus: %{dm: dm, group: group, scoped: scoped}}, state}
      else
        {:error, reason} -> {:error, {:set_commands_failed, reason}, state}
      end
    else
      {:ok, %{ok: true, command_menus: :unsupported}, state}
    end
  end

  defp set_command_scope(state, scope_name, telegram_scope) do
    commands = Adapter.call(state.command_router, :command_menu, [scope_name, state])

    payload = %{
      commands: commands,
      scope: %{type: telegram_scope}
    }

    case Client.set_my_commands(state.client, payload, client_opts(state)) do
      {:ok, _response} -> {:ok, length(commands)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Per-chat menus (0.5.1): Telegram's BotCommandScope narrows a menu to ONE
  # chat ("chat", chat_id) or one member of it ("chat_member", chat_id +
  # user_id) — how a host shows privileged verbs ONLY where its operators
  # live. Display-only: a menu never grants anything; hosts keep gating
  # server-side. Optional router callback:
  #
  #     command_menu_scoped(state) ::
  #       [%{scope: %{type: "chat" | "chat_member", chat_id: integer(),
  #                   optional(:user_id) => integer()},
  #          commands: [%{command: _, description: _}]}]
  #
  # Absent callback / [] = the pre-0.5.1 behavior. A malformed entry fails
  # the whole action loudly — an operator menu silently not appearing is
  # exactly the drift set_commands exists to prevent.
  defp set_scoped_menus(state) do
    if Adapter.exported?(state.command_router, :command_menu_scoped, 1) do
      entries = Adapter.call(state.command_router, :command_menu_scoped, [state])

      Enum.reduce_while(List.wrap(entries), {:ok, 0}, fn entry, {:ok, count} ->
        with %{scope: %{type: type, chat_id: chat_id} = scope, commands: commands}
             when type in ["chat", "chat_member"] and is_integer(chat_id) and
                    is_list(commands) <- entry,
             {:ok, _} <-
               Client.set_my_commands(
                 state.client,
                 %{commands: commands, scope: scope},
                 client_opts(state)
               ) do
          {:cont, {:ok, count + 1}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
          bad -> {:halt, {:error, {:bad_scoped_menu_entry, bad}}}
        end
      end)
    else
      {:ok, 0}
    end
  end

  defp addressed?(event, state) do
    Addressing.addressed?(event, state.bot_username || discover_username(state),
      fail_open_without_username?: state.fail_open_without_username?
    )
  end

  defp discover_username(state) do
    case Client.get_me(state.client, client_opts(state)) do
      {:ok, %{"username" => username}} -> username
      _ -> nil
    end
  end

  defp demonitor_poll(%{poll_ref: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{state | poll_ref: nil, poll_pid: nil}
  end

  defp demonitor_poll(state), do: state

  defp schedule_poll(%{poll_enabled: true} = state) do
    Process.send_after(self(), :poll, poll_delay(state.poll_interval_ms, state.poll_failures))
  end

  defp schedule_poll(_state), do: :ok

  defp poll_delay(base, failures) do
    factor = :math.pow(2, min(failures, 5)) |> round()
    min(base * factor, 60_000)
  end

  defp poll_opts(state) do
    [
      client_opts: client_opts(state),
      timeout_s: state.poll_timeout_s,
      allowed_updates: state.allowed_updates
    ]
  end

  # Trust-gate helpers (0.5.0): sources compare as strings (config may hold
  # atoms, the engine's `from` arrives as either); [] denies everyone.
  defp normalize_sources(l) when is_list(l), do: Enum.map(l, &to_string/1)
  defp normalize_sources(_), do: []

  defp authorized_source?(from, sources), do: to_string(from) in sources

  defp client_opts(state), do: Keyword.merge([token: state.token], state.client_opts)
  defp decode(message) when is_binary(message), do: Jason.decode(message)
  defp decode(message) when is_map(message), do: {:ok, message}
end
