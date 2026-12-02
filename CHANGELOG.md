# Changelog

## Unreleased

- Sender: retain native `reply_contexts` in delivery feedback after inbound-cache
  eviction and held-reply batching, so hosts can acknowledge only completed turns.
- Sender: optional `track` on `send`/`emit`; on success the requester gets a
  `delivery_sent` message with the Telegram `message_id`.
- Sender: explicit `emit` action for `emit_sources` (text, buttons, photo or
  card to a valid `conversation_id`); bypasses reply turn and spam window.
- Sender: add the `turn` control message — binds a slot; each `turn` queues one
  reply allowance (FIFO, bounded, expiring after `turn_ttl_ms`, default 10
  minutes), threaded to its message. `bind_session` is unchanged.
- **Behaviour change** — Session runtime: the default runtime binds with
  `turn` (one reply per routed message, threaded to it). Extra `reply` parts
  within one turn are now DROPPED (audit `:turn_spent`, `reply_suppressed`
  effect), not held and coalesced as before. Hosts whose agents send
  multi-part answers should set `session_opts.binding_protocol: :bind_session`.
- Parser/Ingress: `thread_mode` option (`parse_update/2`, ingress config,
  webhook opts). Default `:forum_topics_only` keeps ordinary group replies in
  thread `0` (only `is_topic_message` keeps its thread); `:telegram_strict`
  uses `message_thread_id` whenever present; a 1-arity function lets the host
  normalize (must return a non-negative integer or integer string; a raise or
  bad return logs and falls back to `:forum_topics_only`). Messages and
  callback queries share the rule. Ingress validates the mode at boot and also
  accepts the two modes as strings.
- Ingress: `status` reports `poll_enabled` and `last_error` (set on poll
  errors and task crashes, cleared on success).
- Session runtime: `session_opts.inject_conversation_env: false` keeps the raw
  conversation ID out of agent environments; `priv/reply.sh` no longer needs it.
- Ingress: direct polling takes a host-local per-token lock first; a duplicate
  poller fails to start before calling Telegram. Lock environment errors (bad
  lock dir) fail open: logged, polling continues unguarded.
  Opt out with `poll_guard: false`.
- Ingress: optional `callback_namespace` guard; foreign or malformed
  `<prefix>:<key>:<payload>` callbacks are acked and skipped.
- Ingress: opt-in `spam_guard` (built-in `SpamGuard` limits or a host fun)
  skips oversized, high-rate and repeated text before session delivery.
- Session runtime: optional `session_opts.runtime_events` hook for cold spawn,
  busy, initializing and failed delivery outcomes.
- Sender: add the opt-in `emit_sources` allowlist for deterministic objects
  that send proactive updates to an explicit `conversation_id`. Entries are
  normalized to strings and agent slot names never match.
- Sender: opt-in per-source `slot_reply_validators` (fun or MFA); rejections
  send nothing and show in audit/status. Agent slots can no longer
  `slot_reply` even when listed in `slot_reply_sources`.
- Sender: opt-in `chat_action` typing lease for trusted helpers
  (`chat_action_sources`); the conversation is resolved from the slot binding.
- Sender: optional `agent_card_guard` host hook rejects unsafe agent-sent
  cards and keyboards before any Bot API call; trusted emits and plain text
  bypass it.
- Sender: add the host-only `handle_agent_reply/4` callback for immutable turn
  context, keeping delayed replies in their original conversation and parent
  after slot reuse without granting the rebound slot edit authority. The reply
  clamp, redaction, and logical delivery feedback remain on the shared path.
- Parser: retain bounded voice-file metadata and topic close/reopen service
  events for host-owned transcription and session lifecycle handling.
- Tests: broaden the product-neutrality guard (importer names, callback
  prefixes, action names, workspace paths) with labelled failures and an
  explicit allowlist.

## 0.6.6 - 2026-09-05

- Ingress: skip a crashing update and advance the polling offset so later
  updates keep flowing; retain the failure count for observability.

- Sender/Delivery: `link_preview_options` is now honoured on the SEND path, so
  a link preview is a per-message decision instead of a transport-wide one.
  `build_send_message/1` hardcoded `disable_web_page_preview: true` and the
  sender built its attrs from a fixed key set with no preview key, so no
  message this transport sent could ever carry a preview and nothing a caller
  put in the message map changed it — while `build_edit_message_text/1` already
  accepted the option, meaning a message could be *edited* into having a
  preview it could never be *sent* with. Same option name and shape as the edit
  builder; read by atom or string key. **The default is unchanged**: with no
  option the payload still carries `disable_web_page_preview: true`, which is
  the right default for an agent quoting a URL mid-thread and the wrong one for
  an operator broadcast — those now differ per message. An explicit option wins
  and the deprecated flag is then omitted (Bot API 7.0 replaced
  `disable_web_page_preview` with `link_preview_options`); a non-object option
  raises rather than being silently dropped. Applied to every chunk of a
  chunked message, since chunking is the transport's own detail and Telegram
  previews at most the first link of each message it actually sends.
- Curl transport removes its private temporary directory after cleaning up the
  request files, instead of leaving one empty directory per request.

## 0.6.5 - 2026-08-21

- Sender: refused actions now reach the host through a new optional
  `DeliveryEffects.action_refused/2,3` hook (`from`, plus `:action` and
  `:reason`). A refusal was previously the one delivery outcome with no trace
  at all: the authorization gate returns an error tuple, but callers using the
  async `deliver_message/4` cast discard it, so a named object missing from
  `send_sources` failed silently and indefinitely with nothing logged, counted,
  or surfaced. The ingress object already reports unauthorized drops; the
  sender now matches it. Optional callback — hosts that don't implement it are
  unaffected, and no delivery behavior changes.
- Ingress: a `:poll` tick now reaps a stale `poll_ref` (latched reference whose
  task is gone, e.g. after crash containment reverted handler state) and
  repolls instead of dropping the tick — previously this silently killed
  polling forever inside a live object. Genuine in-flight polls still
  deduplicate ticks (new `poll_pid` tracking).
- OffsetFile: a failed offset write is now logged (best-effort `:ok` contract
  unchanged). A silently frozen offset makes Telegram re-serve the same
  ≤100-update window forever — total ingestion silence with green health
  gauges.

## 0.6.4 - 2026-08-21

- Parser: photo messages now carry the attached photo's `file_id` as
  `event.photo` (the largest `PhotoSize` — Telegram orders the array smallest
  to largest). The media *kind* alone cannot be re-sent, and a caption command
  (a photo captioned `/verb …`) needs the id to act on the image; hosts can
  feed it straight to `send_photo`/`send_batch`, which already accept a
  file_id or URL verbatim. Absent on non-photo messages and on malformed
  photo arrays. Transport-level only: the id is Telegram's opaque, bot-scoped
  handle; hosts remain responsible for deciding where it may be re-sent.

## 0.6.3 - 2026-08-18

- Sender: accept a plain final response from an agent-shaped slot as a
  conversation-scoped `reply`. This completes the Genswarms `reply_to`
  auto-delivery path for models that return user-facing text instead of using
  the explicit sender action. The existing slot binding remains authoritative,
  so neither plain nor JSON-looking text can choose a different conversation;
  unbound slots continue to fail closed.
- Release metadata and both Mix package versions now point to 0.6.3.

## 0.6.2 - 2026-07-25

- Parser: `event.replied_to` now also carries the direct parent's
  `rich_message` and `reply_markup` when they are maps, so consumers can
  inspect a parent card's visible content and button labels instead of only
  its `message_id`. Absent or non-map values are omitted; nested reply
  chains are still not copied. Both are the raw Telegram maps (string keys,
  unlike the rest of the event); inbound `rich_message` is a `RichMessage`,
  so its content is under `["blocks"]`, not the `html`/`markdown` of the
  outbound `InputRichMessage`. Transport-level only: the whole event, these
  fields included, is handed to the host session runtime verbatim, so hosts
  remain responsible for trust decisions, sanitizing visible content, and
  keeping `callback_data` out of LLM prompts.
- Release metadata and importer guidance now consistently point to
  `genlayerlabs/genswarms-telegram@0.6.2`; the editor Mix package version is
  kept in lockstep with the shared repository tag.
- `CommandRouter` now declares the tuple-adapter `command_menu_scoped/2`
  callback and models the module/tuple callback arities as alternatives,
  matching the adapter behavior without compiler warnings.

## 0.6.1 - 2026-07-20

- New sender config `named_surface`: agent-action groups enabled ONLY for
  trusted deterministic callers (named objects still gated by
  `send_sources`, plus `:internal`) — bound and unbound slots never inherit
  it, and capabilities stay gate-exact. Default `[]` keeps 0.6.0 behavior.
  Lets a host keep a minimal `agent_surface` while its own deterministic
  objects send rich cards (`send_card`/`edit_card`).

## 0.6.0 - 2026-07-16

- New sibling package `genswarms_telegram_editor` (`editor/`): faithful
  browser preview renderer for rich messages, interactive behaviors
  (spoiler, expandable quote, slideshow, details), generic editor shell,
  and the `tags.json` generator↔preview contract enforced from both sides
  in one CI run.
- `Card.examples/0` now covers every block kind and an inline span sampler.
- New `mix editor.fixtures` task bridging rendered examples into the
  editor's node tests.
- Calibration procedure + per-tag checklist under `editor/priv/calibration/`.
- Editor preview: `tg-emoji` spans keep their id as an escaped
  `data-emoji-id` attribute, so gallery hosts can swap in real custom-emoji
  assets by direct lookup instead of positional pairing.

## 0.5.1 - 2026-07-12

### Added

- Scoped command menus: `set_commands` now also registers per-chat and
  per-chat-member menus via Telegram's narrow `BotCommandScope`s ("chat",
  "chat_member") when the command router exports the new optional
  `command_menu_scoped/1` callback — how a host shows privileged operator
  verbs ONLY in the chat (or to the member) where its operators live.
  Display-only: a menu never grants anything; hosts keep gating
  server-side. Absent callback / `[]` = the pre-0.5.1 behavior; a
  malformed entry fails the action loudly (an operator menu silently not
  appearing is exactly the drift `set_commands` exists to prevent). The
  ack's `command_menus` gains a `scoped` count.


## 0.5.0 - 2026-07-11

### Added

- **`agent_wake`** (privileged ingress action, spec 2026-07-08 Lane B): an
  operator speaks THROUGH a conversation's own agent.
  `{"action":"agent_wake","conversation_id":…,"prompt":…,"kind":…}` — gated
  by the new `wake_sources` config (engine-stamped senders; default `[]` =
  disabled). The prompt is delivered into the session via the existing
  delivery chain as an OPERATOR event: transcript role `:operator` (never
  `:user`), wrapped in a FIXED package envelope ("the user did NOT send a
  message … if you have nothing genuinely valuable to say, output nothing
  at all") — callers choose the prompt, never the framing. Admission stays
  the session runtime's: an `ensure_session` refusal (`{:skip, reason}`)
  surfaces in the ack as `skipped`; a delivered wake acks `woken` (never
  `routed`). The reply, if any, rides the normal bound-slot → sender path —
  no new send surface. `after_routed` sees `kind: :wake`.
  Review hardening (2026-07-11): the delivered TURN carries `role:`
  (`:user` | `:operator`) so transcript-owning runtimes record wakes
  honestly (the context-store `after_turn` hook alone is invisible to
  hosts running `memory_policy: :none`); a REFUSED wake never reaches the
  `on_skipped` inbound effect (that hook is the hosts' redelivery seam —
  a queued wake would replay operator text as a forged user update
  later); a malformed `kind` (map/number) falls back to `"operator"`
  instead of crashing the ingress. Second pass (2026-07-12): the wake cid
  is FULLY validated (`ConversationId.valid?/1`) before touching the
  session runtime — a malformed cid would bind a session to a garbage
  string and misderive the Telegram target. Documented boundary: wake
  spawn admission belongs to the session runtime (`ensure_session`
  `{:skip, reason}`), NOT the poll-loop's `max_new_sessions_per_poll`
  (wakes don't ride polls) — see the `wake_sources` schema description.

### Changed (BREAKING)

- **`inject_update` is now from-gated** by the new `inject_sources` config
  (default `[]` = disabled). A synthetic update re-enters the full pipeline
  as if Telegram delivered it — before this gate ANY neighbor with an edge
  to the ingress (including an LLM-run object) could forge a user message;
  the edge added for wake must not silently keep that surface open.
  Consumers must list their legitimate injectors explicitly (e.g. a burst
  drainer replaying queued turns: `inject_sources: [:proactive]`).
- `config_schema` gains `wake_sources` + `inject_sources` (trust surface,
  never `x-mutable`); `interface/0` advertises `agent_wake`.

## 0.4.8 - 2026-07-09

### Added

- Synthetic ingress batches may carry `pending_message_ids`; the parser now
  preserves these host-supplied original Telegram ids on the normalized event.
  This lets a host correlate every member of a folded batch without changing
  normal Telegram update handling.
- Sender `after_delivery` metadata now includes the validated
  `reply_to_message_id` for text and rich replies. Hosts can therefore resolve
  durable inbound work only after Telegram accepts the reply, using the exact
  tag that the sender actually used.

## 0.4.7 - 2026-07-09

### Added

- Sender: the sendPhoto→text fallback is no longer silent. A rejected
  `send_photo` logs a warning with Telegram's reason and fires the new optional
  `photo_fallback(payload, reason)` delivery-effects hook before downgrading to
  the text send — hosts can log/metric the failure (previously an imageless
  delivery left zero trace, making rejected campaign images undiagnosable).
  Hosts without the hook see the old behavior plus the package-side warning.

## 0.4.4 - 2026-07-08

### Fixed

- Sender `flush_held` tolerates a non-ok send: the coalesce flush hard-matched
  `{:ok, state} = do_send_text(...)` inside `handle_info`, so any future
  error-shaped return would MatchError on a timer and kill the sender object
  (dead slot claims, wiped mailbox — the same trap as the 2026-07-07 prod
  crash-loop, one layer down). The result is now cased: ok stamps reply+sig as
  before; anything else keeps the sender alive — a failed flush loses the held
  tail, never the sender, and the failure stays in the delivery audit.

## 0.4.3 - 2026-07-07

### Added

- Sender claim re-seed at init: new optional delivery-effects callback
  `current_bindings/0` (or `/1` for tuple adapters). The sender's
  slot→conversation claims are process-local, so a sender restart used to
  drop in-flight agent replies as "no target" until the conversation's next
  inbound re-bound it. Hosts with a live session registry can now hand the
  current bindings back at init; the seam is TOTAL (a raising or malformed
  host implementation degrades to the old cold start) and hosts without it
  are unchanged.

## 0.4.2 - 2026-07-07

### Changed

- Sender spam window: coalesce instead of swallow. Extra agent replies inside
  the 30s window are now HELD per conversation and flushed as ONE real message
  when the window expires (a rate limit, not censorship) — multi-part answers
  no longer lose their substance to the gate. A new inbound flushes the held
  tail immediately (order preserved); exact replays of the just-delivered text
  still die (the original spam case); caps (3 texts / 3000 chars / 500 cids)
  degrade to the previous pure suppression; rich/card paths keep the previous
  behavior. Wire-compatible: `reply_suppressed` still fires on hold, and the
  flush emits a normal delivery.

## 0.4.1 - 2026-07-07

### Added

- Ingress poller health: `last_poll_ok_ms` / `conflict_count` state (409 replies
  from `getUpdates` bump the latter), an injectable `poll_health_sink` config
  hook (total against a raising sink) fired after every poll result, the
  `status` action reply now surfaces both plus `poll_failures`, and a new pure
  `Genswarms.Telegram.Dashboard.poller_health_block/1` builder shipping the
  `telegram_poller` machine block with `poller_deaf`/`poll_conflict`
  `health_rules` — additive, `dashboard_extension/1`'s output is unchanged.

## 0.4.0 - 2026-07-05

### Added

- `config_schema` (design §14.2.1) on the Ingress `swarm-object.json`, with
  `x-secret`/`x-mutable` annotations, and a `bot_token_env` secret ref so the
  swarm config never carries the literal bot token.

_(Backfilled: this release shipped without a CHANGELOG entry at the time —
see `git log 4da215b..538dd9e`.)_

## 0.3.1 - 2026-07-03

### Added

- Optional `DeliveryEffects` observability hooks (`reply_suppressed`,
  `progress_sent`, `reply_unresolvable`) for the hookless sender paths that
  `after_delivery` cannot see.

_(Backfilled: this release shipped without a CHANGELOG entry at the time —
see `git log 744a183..4da215b`.)_

## 0.3.0 - 2026-07-03

### Added

- `Genswarms.Telegram.Dashboard`: reference session shaping (labels, dm/group
  kind, `transport_ref`) plus this package's `dashboard_extension/1`
  implementation of the genswarms-dashboard extension contract (schema 1).

_(Backfilled: this release shipped without a CHANGELOG entry at the time —
see `git log 7f16d5b..744a183`.)_

## 0.2.1 - 2026-07-02

### Documentation

- Added the `genswarms-telegram-use` Claude Code skill and declared it in
  `swarmidx.json` via the manifest `skill` field, so consuming agents can load
  package usage guidance through swarmidx.

## 0.2.0 - 2026-07-02

### Security

- Added a default-deny scoped action gate for every sender action. Agent actions
  are conversation-scoped to the caller's bound slot, while operator groups are
  denied unless the host explicitly grants each group through `action_grants`.
- Classified operator groups for chat administration, business, payments, gifts,
  stories, sticker management, bot profile, managed bots, inline operations,
  verification, passport, games, utility, message operations, and infrastructure.
- Added `agent_surface`, `action_grants`, `audit_sources`,
  `own_message_window`, and related gate metadata so hosts can expose only the
  surfaces they intend.
- Made `audit` require configured `audit_sources` instead of being
  unauthenticated.
- Scoped own-message edit and delete actions to messages sent by the same
  calling slot and within the configured own-message window.
- Routed ingress command replies through the sender so rate limiting,
  redaction, delivery audit, and target authorization are applied consistently.

### Agent surface & discovery

- Derived `capabilities` from the action table and made it caller-specific so it
  advertises only actions the caller may actually use, including card schema
  details and Telegram Bot API 10.1 targeting.
- Added teaching `validate_card` errors with paths and hints for agent
  authoring.
- Added curated, round-trip-verified `examples` for card and rich message
  authoring.
- Shipped a flat `priv/agent-guide/` for consumers that need file-based agent
  guidance.
- Added inbound `replied_to` and quote parsing plus outbound
  `ReplyParameters` quote fields; quote fields are accepted only with a
  `reply_to_message_id`.
- Reclassified one-shot `send_chat_action` and `send_rich_raw` as restricted
  operator/infrastructure actions while keeping system-managed typing unchanged.

### Structure

- Split `Genswarms.Telegram.Delivery` internals into per-group submodules under
  `lib/genswarms/telegram/delivery/` while preserving the public delivery API.

### Neutrality

- Scrubbed shipped fixtures and documentation for product-neutral package
  language.
- Added a static neutrality test to keep product-specific terms out of shipped
  files.

### Added

- Added a structured Telegram card/rich-message layer with safe rendering for
  headings, paragraphs, lists, checklists, tables, details, quotes, code,
  dividers, media, collages, slideshows, references, time, maps, and draft-only
  thinking blocks.
- Added structured inline rich-text spans for bold, italic, underline,
  strikethrough, spoiler, mark, code, subscript, superscript, links, custom
  emoji, date-time, mentions, inline math, email, phone, bank-card, hashtag,
  cashtag, bot-command, anchor, and reference forms.
- Added structured rich-card rendering for Bot API math blocks, anchors,
  blockquote aliases, preformatted aliases, ordered-list attributes, and
  quote/pullquote credits.
- Added Telegram rich message delivery actions: `capabilities`, `examples`,
  `validate_card`, `send_card`, `stream_card`, `edit_card`, and
  `send_rich_raw`.
- Added `stream_text` support for Telegram `sendMessageDraft` alongside
  `sendRichMessageDraft`.
- Added sender delivery for media, live photos, video notes, media groups,
  stickers, polls/quizzes, locations, venues, contacts, and dice.
- Added agent-facing one-shot `send_chat_action` and non-paid `set_reaction`
  sender actions.
- Added agent-facing `edit_message`, `edit_caption`, `edit_reply_markup`, and
  `stop_poll` actions with inline-keyboard-only edit markup validation.
- Added agent-facing message lifecycle and native edit actions for
  copy/forward/delete, media edits, and live-location edits/stops.
- Added native Telegram checklist send/edit actions with business-connection
  validation, task normalization, and documentation distinct from rich-card
  checklist blocks.
- Added monetization/game message actions for paid media, invoices, and games
  with Stars, price, payload, and Pay-button validation.
- Added payment lifecycle actions for invoice links, shipping/pre-checkout
  answers, Star refunds, and Star subscription cancellation/re-enable.
- Added Telegram Stars and Gifts actions for bot Star balances/transactions,
  available gifts, sending gifts, gifting Premium, business Star transfers,
  gift listing, gift conversion, upgrades, and transfers.
- Added organization verification and managed-business account actions for
  verification, business message read/delete, profile fields, profile photos,
  and gift settings.
- Added guest-query answers, chat boost/business connection reads, managed-bot
  token/access operations, user personal-chat message reads, suggested-post
  approval/decline, Telegram Passport error reporting, and game score/high-score
  actions.
- Added bot profile/configuration actions for commands, localized name and
  descriptions, profile photo, chat menu button, and default administrator
  rights.
- Added inline/Web App response actions for callback queries, Web App queries,
  inline queries, prepared inline messages, and prepared keyboard buttons.
- Added managed-business story actions for posting, reposting, editing, and
  deleting Telegram stories with content and active-period validation.
- Added chat administration, invite-link, join-request, reaction-deletion, chat
  profile/info, and forum-topic actions with Telegram permission/range
  validation.
- Added utility actions for `logOut`, `close`, file lookup, user profile
  photo/audio reads, and user emoji status updates.
- Added sticker-set management actions for sticker lookup, custom emoji lookup,
  uploads, set creation, add/replace/delete operations, emoji lists, keywords,
  mask positions, thumbnails, and set deletion.
- Expanded safe inline-keyboard normalization to cover URL, callback, Web App,
  switch-inline, chosen-chat switch-inline, copy-text, and pay buttons.
- Added safe `reply_markup` normalization for reply keyboards, keyboard removal,
  and force-reply prompts while preserving `buttons` as inline-keyboard shorthand.
- Added machine-readable capability cataloging for agent-safe actions and
  restricted Bot API areas that require host policy or permissions.
- Documented the card protocol in `docs/telegram-cards.md` and included docs in
  package files.
- Hardened invalid payload handling so agent-facing sender actions return
  structured errors instead of raising.

## 0.1.7 - 2026-07-01

- Declared `:crypto` as an OTP application because bot fingerprints, offset
  paths, and curl temp names use crypto helpers at runtime.
- Preserved reply threading on photo sends and photo fallback paths.
- Added generic webhook registration client helpers for `setWebhook`,
  `deleteWebhook`, and `getWebhookInfo`.
- Made durable `MEMORY.md` context opt-in by defaulting ingress
  `memory_policy` to `:none`.
- Documented tuple adapter callback arities for host adapters configured as
  `{Module, opts}`.

## 0.1.6 - 2026-07-01

- Corrected the published README release metadata so the package artifact points
  at the current swarmidx and Git refs.

## 0.1.5 - 2026-07-01

- Moved robust generic sender mechanics into the reusable package: bounded async
  batch draining, rate limiting, typing keepalive, owed-turn duplicate reply
  suppression, progress edit coalescing/expiry, public delivery helper wrappers,
  and response classification helpers.
- Kept host-specific delivery side effects behind the delivery effects adapter.
- Aligned the session runtime behaviour with the modern ingress contract, wired
  routed-update effects, and exposed a generic command-menu registration action.
- Hardened command detection for leading-whitespace slash commands and preserved
  Telegram `chat.type` in parsed events so hosts can scope member events safely.

## 0.1.4 - 2026-07-01

- Added public generic Telegram addressing helpers.
- Added public generic spam guard helpers.
- Added safe inline-keyboard normalization, including `action` callback aliases.
- Added single-file offset helpers for hosts with existing getUpdates offset files.
- Updated ingress and sender objects to use the new generic helpers.

## 0.1.3 - 2026-07-01

- Corrected the public swarmidx scope to the token-backed registry scope.
- Documented the published package as `swarmidx:acastellana/genswarms-telegram@0.1.3`.

## 0.1.2 - 2026-07-01

- Added tuple adapter support for host-specific stores, identity sinks, command routers, inbound effects, session runtimes, and delivery effects.
- Added inbound effects hooks for spam guards, skipped updates, and non-text handling.
- Extended ingress routing so command routers can return GenSwarms sends as well as direct Telegram replies.
- Extended session runtime callbacks with event-aware `ensure_session/3` and structured `deliver_turn/3`.
- Extended sender delivery hooks for logical delivery outcomes, unreachable chats, dry-run delivery, batch metadata, and dashboard delivery status.

## 0.1.1 - 2026-07-01

- Hardened Telegram response classification for dead chats, transient API errors,
  and success bodies without a `result` key.
- Made outbound chunking preserve newline content exactly while still preferring
  newline boundaries and UTF-16-safe hard splits.
- Added sender-compatible `disable_web_page_preview` in sendMessage payloads.
- Added host-compatible identity aliases in parsed events.
- Skipped dedupe writes for malformed non-integer update ids.

## 0.1.0 - 2026-07-01

- Initial reusable Telegram transport package for GenSwarms.
- Added Telegram ingress and sender object handlers.
- Added curl and fake Bot API clients.
- Added update parsing, delivery payloads, safe formatting, webhook helpers, polling helpers, file store, and durable `MEMORY.md` context.
- Added slot-bound reply enforcement, command routing, progress edits, reply threading validation, and package tests.
