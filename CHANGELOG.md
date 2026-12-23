# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [0.3.1] - 2026-12-23

### Security

- Require Plug 1.21.0 or later to prevent other local users from reading temporary uploads ([CVE-2026-155471](https://cna.erlef.org/cves/CVE-2026-155471.html)). `Hotline.Webhook` parses only JSON and keeps its existing 1,000,000-byte limit.

## [0.3.0] - 2026-12-19

### Breaking

- **License:** Hotline is licensed under Apache-2.0, matching the `LICENSE` file shipped in every release. Earlier package metadata and the README said MIT by mistake.
- **Webhook fails closed:** `Hotline.Webhook` answers `401` to every request when `:webhook_secret` is unset or empty, and logs an error once. To accept unauthenticated requests, set `webhook_secret: :disabled` explicitly.
- **Flow routing:**
  - `Hotline.Flow.Engine` no longer subscribes to updates, and `handles_update?/2` has been removed.
  - Use `use Hotline.Bot, flow_engine: Hotline.Flow.Engine`, or call `Hotline.Flow.Engine.dispatch/2` from your own handler.
  - Commands (text starting with `/`) are never consumed by a flow, so flow steps can no longer match inputs like `/skip`.
- **Client retries:** `Hotline.Client` no longer uses Req's `retry: :transient`.
  - Only connection-refused errors are retried.
  - Timeouts, 429 and 5xx responses come back as `{:error, %Hotline.Error{}}`. This avoids duplicate `sendMessage` deliveries.
  - Redirects are not followed.
- **Node-local updates:** updates are broadcast with `Phoenix.PubSub.local_broadcast/3`. In a cluster, only the node running the Poller or receiving the webhook handles them.
- **Bot `:token` option:** the option is ignored, and passing it logs a warning. Bots always send with the configured token. The option never had an effect.
- **Default flow expiry:** flows idle for 24 hours expire and run `on_cancel/1`. Use `flow_ttl: :infinity` to keep the old behaviour.
- **`Hotline.Store` callbacks:** `put/4` and `delete/3` may return `{:error, term}`, and `get/3` may return `{:error, term}`.
- **Dependency requirements:** `req` is now required at `~> 0.7.5`. `mime` is now a required dependency. `bandit` is no longer declared; add it yourself to serve `Hotline.Webhook.Router`.

### Added

- `Hotline.Flow.Engine.dispatch/2`, plus the `flow_ttl` and `sweep_interval` options.
- `flow_engine:` option for `use Hotline.Bot` (also accepted as a start option).
- `handle_info/2` in bots is overridable. Delegate unknown messages with `super/2`.
- `:req_options` request option that passes Req options through, e.g. timeouts or a test `plug:`.
- `extra` field on every parsed type, holding fields Hotline doesn't model as a map with raw string keys. Unknown update kinds land in `update.extra`.
- `Hotline.delete_webhook/2` takes params, e.g. `drop_pending_updates`.
- `[:hotline, :poller, :error]` telemetry event. `[:hotline, :request, :stop]` metadata gains `result` and `error`.
- Pluggable `Hotline.Store` backends for `Hotline.ChatRegistry`: DETS (the default), ETS, and RocksDB. Use RocksDB by adding `{:rocksdb, "~> 3.1"}` to your app.
- `cache: false` option for `Hotline.ChatRegistry`, which reads straight from the store.
- Formatter rules for the DSL are exported. Add `import_deps: [:hotline]`.

### Changed

- The default DETS store migrates 0.2.x `{chat_id, entry}` records to the new layout on first open.
- `Hotline.ChatRegistry` traps exits so a supervisor shutdown closes the store, and it writes to the store before the cache.
  - A `last_seen`-only change is persisted at most once every 60 seconds.
  - Directories it creates are `0700` and the data file is `0600`. Existing directories, such as `priv/`, are no longer chmodded.
- RocksDB keys are encoded deterministically. The adapter is always compiled and returns `{:error, :rocksdb_not_available}` when `:rocksdb` is missing.
- The Poller backs off exponentially (1 s up to 60 s) on repeated errors, and logs when polling starts failing and when it recovers.
- `Hotline.Stream` raises on 401/404 (bad token or base URL) instead of retrying silently. Other errors are logged and honour `retry_after`.
- Flow `prompt:`/`keyboard:` accept any expression: interpolated strings, module attributes, function calls.
- Flow effects (prompts, callback answers, `on_done`/`on_cancel`) run in the calling process. The Engine itself never does I/O.
- Webhook checks the secret in constant time before parsing the body, limits the body to 1 MB, and answers `400` for malformed updates.
- `Hotline.Config.token!/1` trims surrounding whitespace and rejects a blank token.
- `extract_sender_id/1` and `extract_chat_id/1` support every update type the `on` macro accepts, so allow-listed bots receive inline queries, chat member updates, poll answers and more.
- Command parsing splits on any whitespace. Declaring two commands that map to the same handler is a compile error.

### Fixed

- File uploads (`{:file, path}` / `{:file_content, data, name}`) built multipart parts Req could not encode, so every `send_photo`/`send_document` with a file raised.
- Long polling timed out after Req's 15 s receive timeout while `getUpdates` waited 30 s, so every idle poll failed and was retried.
- `Hotline.BroadwayProducer` stopped fetching after a batch smaller than the outstanding demand. It now fetches in a task, never requests more than 100 updates, keeps no plain token in its state, and ignores stray messages.
- Elixir 1.20+ type warnings ("clause is incompatible") in modules using the Bot DSL.
- `Hotline.edit_message_text/2` raised when Telegram returned `true` for inline messages.
- `on_cancel/1` was not called when `handle_input/3` returned `:cancel`. Exits and throws inside a flow no longer crash the Engine.
- Top-level `nil` params are dropped instead of being sent as `""` in multipart requests.
- A non-JSON response is reported as a transport error, and the bot token is redacted from every error message.
- Store adapters return errors instead of raising.

## [0.2.1] - 2026-07-05

### Security

- `allow` / `allowed_ids` fail closed. A declared allow-list that resolves to `[]` (`allow []`, `allow {:config, key}` with the key unset, or `allowed_ids: []`) now **rejects everyone** and logs a warning. In 0.2.0 it accepted everyone.
- The bot token is stripped from stored Bot options and redacted from `:sys.get_status/1` and crash reports for `Hotline.Poller`, `Hotline.Flow.Engine` and bots.
- `Hotline.ChatRegistry` restricts its DETS directory to `0700` and its file to `0600`.

### Fixed

- `Hotline.Flow.Engine` isolates per-chat failures. A raising sender or a broken flow module no longer crashes the Engine or drops other chats' flows.
- DETS writes are flushed so records survive an unclean shutdown.

## [0.2.0] - 2026-03-28

### Added

- **Bot DSL**: declarative `command` and `on` macros for routing updates without manual pattern matching.
- `allow` macro for compile-time access control (literal IDs or `{:config, key}`).
- `extract_chat_id/1` and `parse_command/1` public helpers on `Hotline.Bot`.
- DSL bot example (`examples/dsl_bot.exs`).

### Changed

- `handle_update/2` is now an optional callback; DSL bots don't need it.
- Compile-time `allow` IDs merge with the runtime `allowed_ids` option.
- Hybrid bots (DSL plus a manual `handle_update/2`) dispatch through the DSL first, then fall back via `super`.

### Fixed

- `Hotline.Type`: `Map.get` type warnings on modules without nested types.
- `Hotline.Flow`: redundant clause warnings when a flow defines its own `on_done/1`/`on_cancel/1`.

## [0.1.7] - 2026-03-21

### Changed

- Examples are included in the Hex package and the docs.

### Fixed

- ExDoc warnings for example links in the README.

## [0.1.5] - 2026-03-21

### Added

- **Flow DSL**: `Hotline.Flow`, `Hotline.Flow.Engine` and `Hotline.Flow.Runner` for multi-step conversations with validation, branching and inline keyboards.
- CI pipeline with tag-driven Hex publishing.

## [0.1.0] - 2026-03-20

### Added

- Core Telegram Bot API client (`Hotline.Client`) with JSON and multipart support.
- Type system with the `use Hotline.Type` macro and automatic nested parsing.
- Seed types: `User`, `Chat`, `Message`, `CallbackQuery`, `Update`.
- Cascading config resolution: opts, then app env, then system env, then defaults.
- Structured error types with `retry_after` extraction.
- Long-polling via `Hotline.Poller` with 409/429 handling.
- Webhook support via the `Hotline.Webhook` Plug, with secret token verification.
- `Hotline.Webhook.Router` for standalone Bandit deployment.
- Bot behaviour (`use Hotline.Bot`) with PubSub-driven update handling.
- `allowed_ids` option to restrict bots to specific Telegram user IDs.
- `Hotline.ChatRegistry` for tracking known chats in ETS/DETS.
- Lazy `Hotline.Stream` for IEx exploration.
- Optional `Hotline.BroadwayProducer` for pipeline processing.
- Top-level API: `get_me`, `send_message`, `send_photo`, `send_document`, `answer_callback_query`, `edit_message_text`, `delete_message`, `set_webhook`, `delete_webhook`.
- Code generator (`mix hotline.gen`) that reads the Bot API spec.
- Telemetry events for requests and received updates.
