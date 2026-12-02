# GenSwarms Telegram

Reusable Telegram transport and GenSwarms object handlers.

The package gives a swarm Telegram ingress and sender objects without product
persona, private policy, quota logic, or domain commands.

## Install

```elixir
def deps do
  [
    {:genswarms_telegram, github: "genlayerlabs/genswarms-telegram", tag: "v0.6.3"}
  ]
end
```

Runtime tools used by defaults:

- `curl` for `Genswarms.Telegram.Client.Curl`;
- `jq` and `swarm-msg` for `priv/reply.sh`.

This is a GenSwarms handler package. `genswarms` is a peer/runtime dependency
provided by the host app; the default session runtime calls GenSwarms modules
dynamically when `session_opts.swarm_name` and `session_opts.agent_template` are
used. Consumers that do not want dynamic GenSwarms spawning can inject their own
`deliver` function or replace the session runtime.

## What Importers Get

- `Genswarms.Telegram.Objects.Ingress` — GenSwarms-native Telegram ingress handler
  with `inject_update`, optional `getUpdates` long polling, update dedupe, webhook
  forwarding support, callback acking, group addressing gates, identity hooks, and
  per-conversation session delivery through an injected runtime. Command-router
  replies are sent through Telegram before the update is marked processed.
- `Genswarms.Telegram.Objects.Sender` — outbound Telegram handler with slot-to-chat
  binding, fail-closed agent replies, async bounded `send_batch`, typing keepalive,
  owed-turn duplicate reply suppression, progress edit coalescing, inline keyboards,
  photo fallback, text/rich draft streaming, rich cards,
  media/poll/place/contact/dice delivery, live photo, video note, media group
  delivery, rate-limited chunking, parse-error plain-text retry, recent
  reply-tag validation, and a bounded audit trail.
- `Genswarms.Telegram.Client.Curl` — default shell-native Bot API adapter. It keeps
  bot tokens out of argv by using short-lived curl config/body files.
- `Genswarms.Telegram.Client.Fake` — deterministic test adapter.
- `Genswarms.Telegram.Poller` and `OffsetFile` — pure `getUpdates` offset/payload
  helpers, including a single-file offset adapter for hosts with existing state.
- `Genswarms.Telegram.Parser`, `Delivery`, `Buttons`, `Capabilities`, `Card`,
  `RichMessage`, `Addressing`, `SpamGuard`, `Format`, `ConversationId`,
  `Webhook` — pure Telegram update, payload, button, capability catalog,
  structured card, rich-message, addressing, spam-guard, formatting, id, webhook
  decode, and webhook registration helpers.
- `Genswarms.Telegram.Store.File` and `Context.MemoryMd` — minimal local
  adapters for bot transport state and optional durable per-conversation
  `MEMORY.md`.
- `priv/reply.sh` — agent reply helper using `GENSWARMS_TELEGRAM_SENDER_OBJECT`.
  The helper does not include a Telegram target in the payload; the sender must
  resolve the target from the caller's bound slot identity.

## What Hosts Provide

The host swarm still owns product commands, persona, policy/privacy objects,
durable application databases, quota/accounting, dashboard sources, and any
product-specific webhooks. The package exposes behaviours for those boundaries.

`Genswarms.Telegram.SessionRuntime.Default` can either call an injected
`session_opts.deliver` function or, when used inside a GenSwarms app, use
`session_opts.swarm_name` plus `session_opts.agent_template` to call
`Genswarms.SwarmManager` / `Genswarms.Agents.AgentServer` dynamically. The
default runtime uses a bounded opaque slot pool; if a slot is reused it unbinds
the previous conversation before binding the new one. GenSwarms object binding is
serialized with an object-state barrier before user text is delivered. Production
systems can replace the runtime when they need a different persistence, spawn, or
eviction policy. Set `session_opts.inject_conversation_env: false` to omit the raw
conversation ID from `session.env` and bwrap, Docker, or local backend environments;
slot binding continues to use the host-side ID. The option defaults to `true`.
Hosts seeking an identity-free agent-visible workspace path must also set
`workspace_by: :slot` (or use a pattern without `{conversation_id}`).

Hosts can observe the default runtime with an optional
`session_opts.runtime_events` function, `fn event, session, context -> ... end`.
Events: `:cold_spawn_started` (a fresh slot, before the agent is spawned and the
first turn delivered), `:session_busy` (agent inbox full), `:delivery_delayed`
(agent still initializing) and `:delivery_failed` (any other delivery error or
exit). `session` is the runtime's own slot state and `context` holds only
`:reason`; message text is never passed. The package sends no user-facing copy;
the hook decides whether to notify, log or ignore. Hook errors are logged and
swallowed. Without the hook the runtime behaves as before.

Delivery errors repeat. When delivery returns an error such as
`{:error, :inbox_full}`, ingress keeps the update and retries it on every poll
cycle until it succeeds, so `:session_busy` (and likewise `:delivery_delayed`
or `:delivery_failed`) fires again for the same message on each retry.
`:cold_spawn_started` fires only once. A host that notifies the user from the
hook must de-duplicate, e.g. once per conversation and reason.

For delayed agent completions, hosts can call the native sender callback
`handle_agent_reply(from, text, context, state)` with immutable turn metadata:

```elixir
%{conversation_id: "tg:-100123:7", reply_to_message_id: 42}
```

Capture this context when accepting the turn; use `nil` for an unthreaded parent.
The callback uses the original conversation even after the slot is rebound or
unbound, preserving reply suppression, redaction, and delivery feedback. It never
changes the slot binding or grants a rebound slot ownership of the old reply.
Parents are validated against the original conversation's recent inbound ids;
unknown parents are omitted. Held replies keep a parent only when every combined
text shares that parent and sender. Reply surfaces and named-source authorization
still apply, and malformed contexts are dropped. This callback is host-only:
never expose it through agent messages or a Router action. Ordinary `reply` JSON
continues to use the caller's current binding, regardless of payload context.

## Defaults

- App: `:genswarms_telegram`
- Modules: `Genswarms.Telegram.*`
- Swarmidx ref: `swarmidx:genlayerlabs/genswarms-telegram@0.6.3`.
- Sender object: `:telegram_sender`
- Ingress object: `:telegram_ingress`
- Agent conversation env: `GENSWARMS_TELEGRAM_CONVERSATION_ID`, injected by
  default; disable with `session_opts.inject_conversation_env: false`.
- Reply helper sender env: `GENSWARMS_TELEGRAM_SENDER_OBJECT`
- Linux state dir: `${XDG_STATE_HOME:-$HOME/.local/state}/genswarms/telegram`
- Workspace root: `${TMPDIR:-/tmp}/genswarms-telegram`
- Memory policy: `:none` by default; use `memory_policy: :dm_only` or
  `memory_policy: :all` with `Context.MemoryMd` to persist conversation context.

## Client Adapters

`Genswarms.Telegram.Client.Curl` is the default runtime adapter. It keeps bot
tokens out of argv by writing the Telegram URL to a short-lived curl config file.

`Genswarms.Telegram.Client.Fake` is the test adapter and records Bot API calls
without network access.

Normal CI should use `Client.Fake`. Live Telegram smoke tests should be explicit
release checks with disposable credentials, because `getUpdates` is single-consumer
per bot token.

With `poll_enabled: true`, `Ingress.init/1` first takes a host-local lock per
bot token: a Unix-domain socket, abstract on Linux and a file in `/tmp`
elsewhere (never under `TMPDIR`, so every process on the host agrees), named by
a hash of the fingerprint of the token `getUpdates` uses, or of `bot_ref` when
no token resolves; never the raw token. A second ingress polling the same token
on the same host fails to start with `{:error, {:poll_locked, key}}` before its
first poll. The lock is released in `terminate/2`, and by the OS if the owner
dies. Any other lock error (lock dir not writable) is logged and polling
continues without the guard. `poll_enabled: false` (webhook-only, injected
updates) takes no lock; set `poll_guard: false` to opt out for custom poller
setups. Pollers on other hosts still surface only as `conflict_count`.

## Poller health

Ingress state carries two extra fields for whoever operates the poll loop:
`last_poll_ok_ms` (timestamp of the last poll that finished without error)
and `conflict_count` (bumped only on a `getUpdates` 409, never on other poll
failures). Both surface in `{"action":"status"}` alongside the existing
`poll_failures`, plus `poll_enabled` (`false` means polling is off, not
unhealthy) and `last_error` (inspected reason of the latest poll error or poll
task crash; `nil` again after the next successful poll). `ok` in `status`
only means the object answered; read poll health from `poll_enabled`,
`poll_failures` and `last_error`. `last_error` is truncated and has the bot
token replaced with `[REDACTED]`.

A host can also inject `poll_health_sink` — a 1-arity fun in ingress config,
called after every poll result (success and failure alike) with
`%{last_poll_ok_ms:, conflict_count:, poll_failures:, at_ms:}`. A
raising/throwing sink is caught and never breaks the poll loop. Because it's
a function value, this seam is Elixir-config only — there is no JSON IR
shape for it.

`Genswarms.Telegram.Dashboard.poller_health_block/1` turns that same shape
(minus `at_ms`) into a pure machine block, additive to `dashboard_extension/1`
(the host feeds it the sink's map; `nil` — no poller configured — returns
`%{}`):

```elixir
%{
  "telegram_poller" => %{
    "v" => 1,
    "last_poll_ok_ms" => 1780982400000,
    "conflict_count" => 0,
    "poll_failures" => 0,
    "health_rules" => [...]
  }
}
```

The two shipped rules: `poller_deaf` (warn — no successful poll in over 2
minutes, only once a first success has happened) and `poll_conflict` (warn —
`conflict_count` increased since the last observation). Conflicts matter
because `getUpdates` is single-consumer per bot token — a 409 means a second
poller is fighting over the same token, which silently drops updates for
whichever loses the race.

**These rules are inert today.** Nothing in this repo, or anywhere yet,
evaluates `health_rules` — there is no observer that implements the grammar.
Until one is wired up, `telegram_poller.health_rules` is just data returned
alongside the numbers.

## Inbound spam guard

Off by default. Set `spam_guard` in ingress config to gate addressed text
messages after the addressing checks and before any session spawn or delivery:

- `spam_guard: true` — built-in `SpamGuard` defaults (60s window, 6 messages
  per `{chat_id, user_id}`, 3 repeats of the same normalized text, 3000 chars).
- `spam_guard: %{window: 60, max_per_min: 6, max_repeat: 3, max_chars: 3_000}`
  — tune any limit; `0` disables that limit.
- `spam_guard: fn event -> :pass | {:skip, reason} end` — host policy instead.

Skipped messages never reach the session runtime; they return
`%{ok: true, skipped: reason}` and fire `on_skipped/4` like other skips
(`"text_too_long"`, `"per_minute"`, `"repeat"`). Guard state is bounded:
entries store a text hash, each key keeps at most the larger of 100,
`max_per_min` and `max_repeat` entries (both limits must be at most 1000), and past 10,000 keys the least-recent half is
evicted. `max_chars` counts the raw text. A raising host fun is logged and the
message passes; any other `spam_guard` value raises at boot.

## Topic thread normalization

Telegram sets `message_thread_id` on any group reply (it is the reply-chain
root), not only on forum topics. `thread_mode` in ingress config (or the
`thread_mode:` option of `Parser.parse_update/2` and `Webhook.parse/3`) picks
how it maps to `tg:<chat_id>:<thread_id>`, for messages and callbacks alike:

- `:forum_topics_only` (default) — only messages with `is_topic_message` keep
  their thread; ordinary group replies stay in the main conversation, thread `0`.
- `:telegram_strict` — use `message_thread_id` whenever present (each reply
  chain becomes its own conversation).
- `fn message -> thread_id end` (Elixir config only) — gets the raw Telegram
  message map and must return a non-negative integer or integer string (`0` =
  main conversation). A raise or any other return is logged and falls back to
  `:forum_topics_only`.

The two modes may be given as strings (JSON config). Any other value raises at
boot.

## Security Model

Agents do not choose Telegram targets. Sender binds an opaque slot to a
conversation id and forces replies from that slot back to the bound conversation.
Agent-like unbound slots fail closed. Explicit `conversation_id` targets are
accepted only from configured sender sources such as the ingress object or batch
senders. This assumes replies arrive at the sender from the GenSwarms agent slot
identity; shell helpers must be executed inside that bound agent context. In the
default GenSwarms runtime, ingress performs the sender binding before delivering
user text to the agent.

Durable `MEMORY.md` files live outside reusable slot workspaces:

```text
<state_dir>/<bot_fingerprint>/conversations/<encoded_conversation_id>/MEMORY.md
```

The agent can see a copy at `<workspace>/MEMORY.md`, but slot workspaces are
temporary and can be wiped safely.

By default, `Ingress` uses `memory_policy: :none`, so no durable `MEMORY.md`
files are created unless the host opts in. `memory_policy: :dm_only` persists
only private chats; `memory_policy: :all` also persists group and topic context.

## Callback Namespaces

Inline-keyboard callbacks outlive the process that sent them. When several
workspaces or deployments share one bot (or one dev router), a button pressed
on an old message can reach a process that never created it. Enable the guard
in each deployment with its own key:

```elixir
callback_namespace: %{prefix: "ns", key: "workspace-a"}
```

Build button data with `Genswarms.Telegram.CallbackNamespace.wrap(payload, ns)`,
which produces `<prefix>:<key>:<payload>`. Ingress then acks every callback and:

- `<prefix>:<own key>:<payload>` — routed to the command router as `<payload>`;
- `<prefix>:<other key>:...` — skipped as `foreign_callback_namespace`;
- anything else under `<prefix>:` (missing or empty key) — skipped as
  `malformed_callback_namespace`;
- data without the prefix — routed unchanged, as before.

Default `nil` keeps every callback unchanged. Prefix and key must be non-empty
and colon-free. Mind Telegram's 64-byte `callback_data` limit when choosing them.

## Object Protocol

Ingress:

- `{"action":"inject_update","update":{...}}`
- `{"action":"status"}`

Sender:

- `{"action":"reply","text":"...","reply_to_message_id":123}`
- `{"action":"send","conversation_id":"tg:123:0","text":"..."}`
- `{"action":"send","conversation_id":"tg:123:0","text":"Choose","reply_markup":{"keyboard":[["Yes","No"]],"resize_keyboard":true}}`
- `{"action":"emit","conversation_id":"tg:123:0","text":"Status updated","buttons":[]}` (`emit_sources` only; also takes `photo` or `card`)
- `{"action":"send_batch","recipients":[{"conversation_id":"tg:123:0"}],"text":"..."}`
- `{"action":"progress","text":"...","conversation_id":"tg:123:0"}`
- `{"action":"typing","conversation_id":"tg:123:0","message_id":123}`
- `{"action":"capabilities"}`
- `{"action":"examples"}`
- `{"action":"validate_card","card":{"title":"...","blocks":[...]}}`
- `{"action":"stream_text","conversation_id":"tg:123:0","draft_id":123,"text":"Working..."}`
- `{"action":"answer_callback","callback_query_id":"cb_123","text":"Done"}`
- `{"action":"answer_inline_query","inline_query_id":"inline_123","results":[{"type":"article","id":"status","title":"Status","input_message_content":{"message_text":"Ready"}}]}`
- `{"action":"answer_web_app","web_app_query_id":"web_123","result":{"type":"article","id":"status","title":"Status","input_message_content":{"message_text":"Ready"}}}`
- `{"action":"answer_guest_query","guest_query_id":"guest_123","result":{"type":"article","id":"status","title":"Status","input_message_content":{"message_text":"Ready"}}}`
- `{"action":"save_prepared_inline_message","user_id":123,"result":{"type":"article","id":"status","title":"Status","input_message_content":{"message_text":"Ready"}}}`
- `{"action":"save_prepared_keyboard_button","user_id":123,"button":{"text":"Choose user","request_users":{"request_id":1}}}`
- `{"action":"get_user_chat_boosts","chat_id":"@channel","user_id":123}`
- `{"action":"get_business_connection","business_connection_id":"biz_123"}`
- `{"action":"get_managed_bot_token","user_id":123}`
- `{"action":"replace_managed_bot_token","user_id":123}`
- `{"action":"get_managed_bot_access_settings","user_id":123}`
- `{"action":"set_managed_bot_access_settings","user_id":123,"is_access_restricted":true,"added_user_ids":[456]}`
- `{"action":"get_user_personal_chat_messages","user_id":123,"limit":5}`
- `{"action":"set_my_commands","commands":[{"command":"start","description":"Start the bot"}]}`
- `{"action":"delete_my_commands","language_code":"en"}`
- `{"action":"get_my_commands","scope":{"type":"default"}}`
- `{"action":"set_my_name","name":"Acme Concierge"}`
- `{"action":"get_my_name","language_code":"en"}`
- `{"action":"set_my_description","description":"support assistant"}`
- `{"action":"get_my_description"}`
- `{"action":"set_my_short_description","short_description":"support assistant"}`
- `{"action":"get_my_short_description"}`
- `{"action":"set_my_profile_photo","photo":{"type":"static","photo":"attach://profile"}}`
- `{"action":"remove_my_profile_photo"}`
- `{"action":"set_chat_menu_button","chat_id":123,"menu_button":{"type":"commands"}}`
- `{"action":"get_chat_menu_button","chat_id":123}`
- `{"action":"set_my_default_administrator_rights","rights":{"can_delete_messages":true},"for_channels":true}`
- `{"action":"get_my_default_administrator_rights","for_channels":false}`
- `{"action":"post_story","business_connection_id":"biz_123","content":{"type":"photo","photo":"attach://story-photo"},"active_period":86400}`
- `{"action":"edit_story","business_connection_id":"biz_123","story_id":13,"content":{"type":"video","video":"attach://story-video"}}`
- `{"action":"delete_story","business_connection_id":"biz_123","story_id":14}`
- `{"action":"send_card","conversation_id":"tg:123:0","card":{"title":"...","blocks":[...]}}`
- `{"action":"stream_card","conversation_id":"tg:123:0","draft_id":123,"card":{"blocks":[...]}}`
- `{"action":"edit_card","conversation_id":"tg:123:0","message_id":123,"card":{"blocks":[...]}}`
- `{"action":"edit_message","conversation_id":"tg:123:0","message_id":123,"text":"Updated","buttons":[[{"text":"Open","url":"https://example.com"}]]}`
- `{"action":"edit_caption","conversation_id":"tg:123:0","message_id":124,"caption":"Updated caption"}`
- `{"action":"edit_media","conversation_id":"tg:123:0","message_id":124,"media_type":"photo","media":"<file_id>"}`
- `{"action":"edit_live_location","conversation_id":"tg:123:0","message_id":124,"latitude":41.3874,"longitude":2.1686}`
- `{"action":"stop_live_location","conversation_id":"tg:123:0","message_id":124}`
- `{"action":"edit_reply_markup","conversation_id":"tg:123:0","message_id":125,"buttons":[[{"text":"Done","callback_data":"done"}]]}`
- `{"action":"copy_message","conversation_id":"tg:123:0","from_chat_id":"@source","message_id":200}`
- `{"action":"copy_messages","conversation_id":"tg:123:0","from_chat_id":"@source","message_ids":[201,202]}`
- `{"action":"forward_message","conversation_id":"tg:123:0","from_chat_id":"@source","message_id":203}`
- `{"action":"forward_messages","conversation_id":"tg:123:0","from_chat_id":"@source","message_ids":[204,205]}`
- `{"action":"delete_message","conversation_id":"tg:123:0","message_id":206}`
- `{"action":"delete_messages","conversation_id":"tg:123:0","message_ids":[207,208]}`
- `{"action":"ban_chat_member","chat_id":-100123,"user_id":42,"revoke_messages":true}`
- `{"action":"create_chat_invite_link","chat_id":-100123,"name":"Support","creates_join_request":true}`
- `{"action":"answer_chat_join_request_query","query_id":"join_123","result":"approve"}`
- `{"action":"delete_all_message_reactions","chat_id":-100123,"actor_chat_id":-100456}`
- `{"action":"create_forum_topic","chat_id":-100123,"name":"Support","icon_color":7322096}`
- `{"action":"close_forum_topic","chat_id":-100123,"message_thread_id":5}`
- `{"action":"get_file","file_id":"<file_id>"}`
- `{"action":"get_custom_emoji_stickers","custom_emoji_ids":["emoji_1"]}`
- `{"action":"create_new_sticker_set","user_id":123,"name":"acme_by_bot","title":"Acme Concierge","stickers":[{"sticker":"attach://sticker","emoji_list":["🪽"],"format":"static"}]}`
- `{"action":"delete_sticker_set","name":"acme_by_bot"}`
- `{"action":"send_media","conversation_id":"tg:123:0","media_type":"animation","media":"https://..."}`
- `{"action":"send_live_photo","conversation_id":"tg:123:0","live_photo":"<file_id>","photo":"<file_id>"}`
- `{"action":"send_video_note","conversation_id":"tg:123:0","video_note":"<file_id>"}`
- `{"action":"send_sticker","conversation_id":"tg:123:0","sticker":"<file_id>","emoji":"👍"}`
- `{"action":"send_media_group","conversation_id":"tg:123:0","media":[{"type":"photo","media":"https://..."},{"type":"photo","media":"https://..."}]}`
- `{"action":"send_paid_media","conversation_id":"tg:123:0","star_count":5,"media":[{"type":"photo","media":"<file_id>"}]}`
- `{"action":"send_poll","conversation_id":"tg:123:0","question":"Pick","options":["A","B"]}`
- `{"action":"stop_poll","conversation_id":"tg:123:0","message_id":126}`
- `{"action":"send_checklist","conversation_id":"tg:123:0","business_connection_id":"biz_123","title":"Launch","tasks":["Draft","Review"]}`
- `{"action":"edit_checklist","conversation_id":"tg:123:0","message_id":127,"business_connection_id":"biz_123","title":"Updated","tasks":["Ship"]}`
- `{"action":"send_invoice","conversation_id":"tg:123:0","title":"Access","description":"Premium","payload":"invoice-1","currency":"XTR","prices":[{"label":"Access","amount":25}],"buttons":[[{"text":"Pay","pay":true}]]}`
- `{"action":"create_invoice_link","title":"Access","description":"Premium","payload":"invoice-link-1","currency":"XTR","prices":[{"label":"Access","amount":25}]}`
- `{"action":"answer_shipping_query","shipping_query_id":"ship_123","ok":true,"shipping_options":[{"id":"standard","title":"Standard","prices":[{"label":"Shipping","amount":5}]}]}`
- `{"action":"answer_pre_checkout_query","pre_checkout_query_id":"pre_123","ok":true}`
- `{"action":"get_my_star_balance"}`
- `{"action":"get_star_transactions","offset":0,"limit":25}`
- `{"action":"get_available_gifts"}`
- `{"action":"send_gift","user_id":123,"gift_id":"gift_123","text":"Enjoy"}`
- `{"action":"gift_premium_subscription","user_id":123,"month_count":3,"star_count":1000}`
- `{"action":"get_business_account_star_balance","business_connection_id":"biz_123"}`
- `{"action":"transfer_business_account_stars","business_connection_id":"biz_123","star_count":100}`
- `{"action":"get_business_account_gifts","business_connection_id":"biz_123","limit":50}`
- `{"action":"get_user_gifts","user_id":123,"exclude_unique":true}`
- `{"action":"get_chat_gifts","chat_id":"@channel","sort_by_price":true}`
- `{"action":"convert_gift_to_stars","business_connection_id":"biz_123","owned_gift_id":"owned_gift_123"}`
- `{"action":"upgrade_gift","business_connection_id":"biz_123","owned_gift_id":"owned_gift_123","star_count":0}`
- `{"action":"transfer_gift","business_connection_id":"biz_123","owned_gift_id":"owned_gift_123","new_owner_chat_id":123,"star_count":0}`
- `{"action":"verify_user","user_id":123,"custom_description":"Official"}`
- `{"action":"verify_chat","chat_id":"@channel"}`
- `{"action":"remove_user_verification","user_id":123}`
- `{"action":"remove_chat_verification","chat_id":"@channel"}`
- `{"action":"read_business_message","business_connection_id":"biz_123","chat_id":123,"message_id":456}`
- `{"action":"delete_business_messages","business_connection_id":"biz_123","message_ids":[456,457]}`
- `{"action":"set_business_account_name","business_connection_id":"biz_123","first_name":"Acme Concierge"}`
- `{"action":"set_business_account_username","business_connection_id":"biz_123","username":"example_bot"}`
- `{"action":"set_business_account_bio","business_connection_id":"biz_123","bio":"support assistant"}`
- `{"action":"set_business_account_profile_photo","business_connection_id":"biz_123","photo":{"type":"static","photo":"attach://profile-photo"}}`
- `{"action":"remove_business_account_profile_photo","business_connection_id":"biz_123","is_public":false}`
- `{"action":"set_business_account_gift_settings","business_connection_id":"biz_123","show_gift_button":true,"accepted_gift_types":{"unlimited_gifts":true,"limited_gifts":false,"unique_gifts":true,"premium_subscription":false}}`
- `{"action":"approve_suggested_post","chat_id":123,"message_id":456}`
- `{"action":"decline_suggested_post","chat_id":123,"message_id":456,"comment":"Needs changes"}`
- `{"action":"set_passport_data_errors","user_id":123,"errors":[{"source":"data","type":"personal_details","field_name":"first_name","data_hash":"hash","message":"Invalid first name"}]}`
- `{"action":"set_game_score","user_id":123,"score":42,"chat_id":"@gamechat","message_id":456}`
- `{"action":"get_game_high_scores","user_id":123,"inline_message_id":"inline-game"}`
- `{"action":"refund_star_payment","user_id":123,"telegram_payment_charge_id":"charge_123"}`
- `{"action":"send_game","conversation_id":"tg:123:0","game_short_name":"trivia_quest"}`
- `{"action":"send_location","conversation_id":"tg:123:0","latitude":41.3874,"longitude":2.1686}`
- `{"action":"send_venue","conversation_id":"tg:123:0","latitude":41.3874,"longitude":2.1686,"title":"HQ","address":"Barcelona"}`
- `{"action":"send_contact","conversation_id":"tg:123:0","phone_number":"+34123456789","first_name":"Example"}`
- `{"action":"send_dice","conversation_id":"tg:123:0","emoji":"🎲"}`
- `{"action":"send_chat_action","conversation_id":"tg:123:0","chat_action":"upload_photo"}`
- `{"action":"set_reaction","conversation_id":"tg:123:0","message_id":123,"reaction":"👍"}`
- `{"action":"send_rich_raw","conversation_id":"tg:123:0","rich_message":{"html":"<h3>...</h3>"}}`
- `{"action":"bind_session","slot":"telegram_agent_0","conversation_id":"tg:123:0"}`
- `{"action":"unbind_session","slot":"telegram_agent_0"}`
- `{"action":"turn","slot":"telegram_agent_0","conversation_id":"tg:123:0","reply_to_message_id":42}`
- `{"action":"slot_reply","slot":"telegram_agent_0","content":"..."}`
- `{"action":"audit"}`

Configure `send_sources`, `progress_sources`, `typing_sources`, `batch_sources`,
and `slot_reply_sources` when non-ingress objects need to target Telegram
conversations directly.

### Who may deliver where

- **Bound agent replies**: an agent slot (`telegram_agent_*`) replies and the
  sender uses the conversation ingress bound to that slot. Any
  `conversation_id` in the payload is ignored; an unbound slot is refused.
- **Slot replies**: an object in `slot_reply_sources` sends `slot_reply` for a
  named slot. The target still comes from that slot's binding.
- **Direct sends**: an object in `send_sources` supplies `conversation_id`
  itself. This is the general explicit-target grant (default: the ingress).
- **Deterministic emits**: an object in `emit_sources` (reminders, alerts,
  workflow status) supplies a valid `conversation_id` for proactive delivery
  on the send path (`send`, `send_card`, media, ...). It grants nothing else:
  no `progress`, `slot_reply`, deletes or operator actions.
- **Explicit emits**: the `emit` action is the auditable form of the above.
  Only `emit_sources` may use it (`send_sources` alone is not enough), the
  payload must carry a valid `conversation_id`, and it takes `text`, optional
  `buttons`, `photo` or `card`. It renders through the normal send path
  (formatting, chunking, parse-error fallback, delivery hooks with
  `origin: :emit`) but is not an agent reply: it never consumes a pending
  reply turn and is never held by the reply spam window.

`emit_sources` entries are compared as strings, so `:reminders` and
`"reminders"` match either way. Agent slot names never qualify, even if listed.
Refused attempts make no Bot API call; they return an error and fire the
`:action_refused` delivery effect.

```elixir
Sender.new(%{token: token, emit_sources: [:reminders, "status_watcher"]})
```

### Agent card guard (host-supplied safety hook)

Some cards carry authority: buttons can stand for workflow confirms, admin
controls or other callbacks only trusted code should produce. The package does
not know your card schema, so it does not judge cards itself. Instead the host
can pass a guard that sees every card or keyboard a bound agent slot tries to
send:

```elixir
agent_card_guard: fn origin, card, sender_state ->
  # origin: %{action: "send_card" | "reply" | "edit_reply_markup" | ...,
  #           from: slot, slot: "telegram_agent_0", conversation_id: bound_cid,
  #           reply_markup: the normalized keyboard that will really be sent}
  # card: the agent's decoded card map, or nil for non-card actions
  if forged?(origin.reply_markup), do: {:reject, :forged_action}, else: :allow
end
```

`{module, fun, extra_args}` also works (called as
`fun(origin, card, sender_state, ...extra_args)`). Any other non-nil value
raises when the sender starts.

- Runs for bound agent slots on `send_card` / `stream_card` / `edit_card`, and
  on any other agent action whose payload carries `buttons` or `reply_markup`
  (`reply`, `send`, media sends, `edit_message`, `edit_caption`,
  `edit_reply_markup`, ...). Plain text with no keyboard skips it.
- Trusted named objects and `:internal` emits are never checked.
- `origin.reply_markup` is the keyboard after merging `reply_markup`, `buttons`
  and card buttons. Once allowed, the message is pinned to exactly that
  keyboard, so no other field can sneak in a different one.
- `conversation_id` is the slot's bound conversation, never the agent's
  requested target.
- A rejection makes no Bot API call, replies `agent_card_rejected` to the
  caller and reports `action_refused(from, %{action: ..., reason:
  {:agent_card_rejected, reason}})` on `delivery_effects` for auditing.
- Fails closed: a raise, throw or exit (`:guard_failed`) or any return other
  than `:allow` / `{:reject, reason}` rejects the message. Unset (the default)
  keeps the old behaviour.

### Delivery feedback for tracked sends

A trusted object that needs the Telegram `message_id` (e.g. to edit a status
card later) adds an opaque `track` to `send` or `emit`:

```json
{"action":"emit","conversation_id":"tg:123:0","text":"Current status","track":{"kind":"status","id":"abc"}}
```

On success the sender messages the requester back:

```json
{"action":"delivery_sent","track":{"kind":"status","id":"abc"},"conversation_id":"tg:123:0","message_id":789,"kind":"text","status":"sent"}
```

- `track` must be a JSON object or string, at most 512 bytes encoded;
  anything else from an authorized caller is refused with `:invalid_track`
  before any Bot API call.
- Feedback goes only to a named, unbound requesting object (never a bound or
  agent slot, never internal jobs), and only when Telegram returned a
  `message_id` (for chunked text, the last chunk's). `kind` is what Telegram
  actually received (`text`, `photo` or `card`): a photo sent as text because
  of a long text or a failed upload reports `text`.
- Untracked sends, refused sources and failed sends get no feedback; failures
  stay in the `audit` trail and the delivery hooks.

### Trusted `slot_reply` content

`slot_reply` lets a trusted helper object answer for an agent slot without
knowing the Telegram target. The payload names only the slot; the sender
resolves the conversation from its own slot binding, which only the binding
authority (ingress) can set. A helper therefore cannot aim a reply at an
arbitrary chat, and a stale or forged `conversation_id` in content has nothing
to override. Agent slots themselves cannot use `slot_reply` (they answer with
`reply`), even if listed in `slot_reply_sources`.

By default content must be non-empty, at most 500 bytes, and must not contain
`tg:`. Give a source a stricter (or different) contract with
`slot_reply_validators`, keyed by source, as a 1-arity fun or an MFA (content
is passed first):

```elixir
slot_reply_sources: [:validator_object, :discovery_object],
slot_reply_validators: %{
  validator_object: &MyHost.short_notice?/1,
  discovery_object: {MyHost.Guard, :valid?, []}
}
```

A configured validator replaces the default checks (content must still be
non-empty text) and approves by returning `true` or `:ok`. Anything else, or a
raise, rejects: nothing is sent, the caller gets `:invalid_slot_reply`, the
host's `action_refused` effect fires with `reason: :slot_reply_rejected`, and
the rejection is recorded in the delivery audit and dashboard status.

### Typing leases for trusted helpers

Trusted helpers listed in `chat_action_sources` (default: none) can hold the
typing indicator for a bound slot while they work:
`{"action":"chat_action","slot":"telegram_agent_0","state":"start"}` /
`"state":"stop"`. The conversation comes from the slot binding; a message that
names `conversation_id` is refused. Typing refreshes every 4s and ends on stop,
reply, unbind, re-bind to another conversation, or after 15 typing
calls (1 initial + 14 refreshes).

### One reply per turn: `turn`

`turn` is the safer binding message. The binding authority sends it once per
inbound user turn; it binds the slot like `bind_session`, and each `turn`
queues one reply allowance (FIFO, bounded, expiring), threaded to its message:

- A `reply` from the slot (or host `handle_agent_reply/4` completion) goes to
  the bound conversation, ignoring any `conversation_id` in the payload, and
  spends the oldest allowance, threaded to that turn's `reply_to_message_id`.
  A reply that names its own `reply_to_message_id` spends that entry instead
  (a `nil` parent counts as not set). If the named message is not queued (for
  example a duplicate answer to a message already answered), it may use an
  unthreaded allowance; otherwise it is suppressed as `:turn_spent` and never
  spends another message's allowance.
- A delayed `handle_agent_reply/4` completion for a conversation the slot has
  since left is delivered to that conversation without touching the new
  conversation's allowances.
- Empty or fully redacted replies send nothing and spend nothing.
- Once the allowances run out, further replies from the slot make no Bot API call:
  they are recorded in `audit` as `{:error, :turn_spent}` and reported via the
  `reply_suppressed` effect with `origin: :turn_clamp`.
- Each `turn` adds one allowance. Overlapping turns for the same conversation
  queue in order (at most 20 per slot, oldest dropped): two user messages
  before the agent answers allow two replies, threaded to the first message
  and then the second. A `turn` without `reply_to_message_id` (for example a
  wake) queues an unthreaded allowance. A `turn` for a different conversation
  drops the queued ones. A repeated `turn` for a message already queued (a
  retried delivery) adds nothing.
- Each queued allowance counts as exactly one owed reply in its conversation,
  so the spam window never holds its answer. An allowance that is answered,
  expires, falls off the bound, or is cleared (a `turn` for another
  conversation, `bind_session`, `unbind_session`) gives that owed reply back,
  so typing stops once the remaining turns are answered. A retried `turn`
  whose allowance had expired counts again.
- Allowances expire after `turn_ttl_ms` (default 600000, 10 minutes; must be
  a positive integer, checked at boot), so a turn the agent never answered
  stops threading later replies to the old message.
- A helper's `slot_reply` never spends the agent's allowance.
- A `turn` flushes any held reply tail for the conversation first, like
  `typing`. A `typing` and a `turn` for the same inbound message owe one reply,
  whichever arrives first.
- `unbind_session` clears the binding and the allowances; unbound agent slots
  still fail closed.

Compatibility: `bind_session` never arms a clamp and clears any earlier `turn`
allowances for the slot, so slots bound with it keep multi-reply behaviour
(subject to the conversation spam window). Only `reply` is clamped; `send`,
cards, and media are not.

`SessionRuntime.Default` sends `turn` by default, once per routed message or
`agent_wake`, with `reply_to_message_id` set to the inbound user message (none
for wakes and button presses). Ingress passes that id to `bind_session/4` as
`opts.reply_to_message_id`, so custom runtimes can use it too.

Behaviour change: under this default, extra `reply` parts within one turn are
**dropped** (audit `{:error, :turn_spent}`, `reply_suppressed` effect), not
held and coalesced as with `bind_session`. Hosts whose agents send multi-part
answers should opt out:

```elixir
session_opts: %{binding_protocol: :bind_session}
```

Structured card usage is documented in [`docs/telegram-cards.md`](docs/telegram-cards.md).
Example sender payloads are available in [`examples/card_actions.exs`](examples/card_actions.exs).

## Testing

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix test
```

Optional live Telegram smoke tests should use separate credentials and should
not be required in regular CI.

### Host-owned voice and topic lifecycle

Parser events optionally include `voice` (Telegram file ID, duration, MIME type
and size) and `topic_event: :closed | :reopened`. They remain non-text events;
the parser does not download files, transcribe audio or grant access. Hosts must
validate the Telegram user and conversation before acting on this metadata.
The Bot API does not provide a corresponding documented topic-deleted event.
