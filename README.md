# Hotline

> Telegram Bot API client and framework for Elixir.

Hotline gives you everything you need to build Telegram bots in Elixir — from quick IEx exploration to production-ready supervised bots with long-polling, webhooks, and Broadway pipelines.

---

## Features

| | |
|---|---|
| **Type-safe** | Parsed Telegram types with nested struct resolution |
| **Long-polling** | Built-in `Hotline.Poller` with offset tracking, 409/429 handling |
| **Webhooks** | `Hotline.Webhook` Plug that requires the secret token (fails closed) |
| **Bot behaviour** | `use Hotline.Bot` for quick PubSub-driven bots |
| **Bot DSL** | Declarative `command` and `on` macros for routing updates |
| **Conversation flows** | Declarative DSL for multi-step conversations with validation and branching |
| **Access control** | Restrict bots to specific user IDs via `allow` or `allowed_ids` |
| **Streaming** | Lazy `Stream.resource` for IEx exploration |
| **Broadway** | Optional `Hotline.BroadwayProducer` for pipeline processing |
| **Telemetry** | Request and update events out of the box |
| **Native JSON** | Uses Elixir 1.18+ built-in `JSON` module for its own encoding and decoding |

## Installation

Add `hotline` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:hotline, "~> 0.3"}
  ]
end
```

Requires **Elixir ~> 1.18**.

To format the DSL (`command`, `on`, `allow`, `step`) without parentheses, add
`:hotline` to `import_deps` in your `.formatter.exs`:

```elixir
[import_deps: [:hotline], inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"]]
```

## Configuration

Three ways to configure, in priority order:

```elixir
# 1. Runtime options (highest priority)
Hotline.get_me(token: "your-bot-token")

# 2. Application environment
# config/config.exs
config :hotline,
  token: "your-bot-token"

# 3. System environment variables
# export HOTLINE_TOKEN="your-bot-token"
```

Surrounding whitespace in the token (e.g. a trailing newline from a secret file)
is trimmed. Bots always send with this configured token; a `token:` option on a
bot is ignored with a warning.

## Quick Start

```sh
HOTLINE_TOKEN="your-bot-token" iex -S mix
```

```elixir
# Verify your bot
iex> {:ok, me} = Hotline.get_me()
{:ok, %Hotline.Types.User{first_name: "MyBot", ...}}

# Find your chat_id — send a message to your bot in Telegram, then:
iex> [update] = Hotline.stream() |> Enum.take(1)
iex> chat_id = update.message.chat.id
7644580464

# Send a message
iex> Hotline.send_message(%{chat_id: chat_id, text: "Hello from Hotline!"})
{:ok, %Hotline.Types.Message{...}}
```

## Building a Bot

### Using the Bot DSL (Recommended)

The Bot DSL provides declarative macros for defining command handlers and
update-type handlers:

```elixir
defmodule MyBot do
  use Hotline.Bot

  command "/start" do
    Hotline.send_message(%{chat_id: chat_id, text: "Welcome! Try /help"})
  end

  command "/ping" do
    Hotline.send_message(%{chat_id: chat_id, text: "Pong!"})
  end

  command "/echo" do
    text = if args == "", do: "Usage: /echo <text>", else: args
    Hotline.send_message(%{chat_id: chat_id, text: text})
  end

  on :message do
    Hotline.send_message(%{chat_id: chat_id, text: "Unknown command. Try /help"})
  end

  on :callback_query do
    Hotline.answer_callback_query(%{callback_query_id: callback_query.id})
  end
end
```

**Dispatch priority:** `command` handlers are checked first, then `on` type handlers, then any manual `handle_update/2` fallback. Handlers that return `{:noreply, new_state}` propagate the new state; any other return defaults to `{:noreply, state}`.

**Available bindings:**

| Context | Variables |
|---------|-----------|
| `command` blocks | `update`, `state`, `chat_id`, `args` |
| `on` blocks | `update`, `state`, `chat_id`, + type variable (e.g. `message`, `callback_query`) |

Commands automatically handle `@botname` suffixes (e.g. `/start@mybot` matches `/start`),
and the command is split from its arguments on the first whitespace. Declaring two
commands that map to the same handler (e.g. `/foo-bar` and `/foo_bar`) is a compile error.

`handle_info/2` is overridable, e.g. for timers. End your clauses with
`def handle_info(msg, state), do: super(msg, state)` so updates keep flowing.

### Manual Approach

For full control, implement `handle_update/2` directly:

```elixir
defmodule MyBot do
  use Hotline.Bot

  @impl Hotline.Bot
  def handle_update(%{message: %{text: "/start", chat: %{id: chat_id}}}, state) do
    Hotline.send_message(%{chat_id: chat_id, text: "Welcome! Try /help"})
    {:noreply, state}
  end

  def handle_update(_update, state) do
    {:noreply, state}
  end
end
```

You can also combine both — DSL handlers run first, unmatched updates fall through to `handle_update/2`.

### Starting a Bot

Add the bot and the poller to your supervision tree. Start the Poller **last**:
its first `getUpdates` returns the backlog Telegram kept while your app was down,
and updates broadcast before a subscriber exists are lost.

```elixir
children = [
  {MyBot, []},
  {Hotline.Poller, []}
]

Supervisor.start_link(children, strategy: :one_for_one)
```

Updates are broadcast on the node-local `"hotline:updates"` PubSub topic, so in a
cluster only the node running the Poller (or receiving the webhook) handles them.
Delivery is at-least-once: a Poller restart may redeliver the last batch. Failed
polls back off (5 s on 409, Telegram's `retry_after` on 429, otherwise
exponential up to 60 s) and are logged when the error starts and when it clears.

### Restricting Access

Restrict at the module level with `allow`, at runtime with `allowed_ids`, or both:

```elixir
# Declarative (compile-time)
defmodule MyBot do
  use Hotline.Bot
  allow [7644580464, 123456789]

  # Or resolve from application config:
  # allow {:config, :my_bot_allowed_ids}

  command "/start" do
    Hotline.send_message(%{chat_id: chat_id, text: "Hello!"})
  end
end

# Runtime
{MyBot, allowed_ids: [7644580464]}

# Everyone (default — omit allow and allowed_ids)
{MyBot, []}
```

Compile-time and runtime IDs are merged. Updates from non-allowed users are dropped
and emit a `[:hotline, :update, :rejected]` telemetry event.

- Omitting both `allow` and `allowed_ids` accepts everyone.
- An allow-list that resolves to `[]` (`allow []`, an unset `{:config, key}`,
  `allowed_ids: []`) rejects everyone and logs a warning at startup.
- The sender is `from.id` for every update type that has one, `user.id` for poll
  answers, and the chat id for channel posts. Updates without a sender (e.g.
  `poll`) are rejected when an allow-list is set.

The sender id comes from the update itself, so with webhooks the allow-list is only
as strong as the webhook secret (see [Webhooks](#webhooks)).

### Chat Registry

Hotline can automatically track all chats your bot interacts with, persisted across
restarts through a pluggable `Hotline.Store` (DETS by default) with an in-memory
read cache in front:

```elixir
children = [
  {Hotline.ChatRegistry, dets_path: "/var/lib/my_app/hotline/chats.dets"},
  {MyBot, []},
  {Hotline.Poller, []}
]
```

Or configure the DETS path globally:

```elixir
config :hotline,
  chat_registry_path: "/var/lib/my_app/hotline/chats.dets"
```

Directories the registry creates are made `0700` and the data file `0600`; existing
directories are left alone, so use a directory your app owns. For large datasets,
use RocksDB (add `{:rocksdb, "~> 3.1"}` to your deps) and skip the in-RAM cache:

```elixir
{Hotline.ChatRegistry,
 store: {Hotline.Store.RocksDB, path: "/var/lib/my_app/hotline/chats.db"},
 cache: false}
```

Upgrading from 0.2.x: the default DETS store migrates existing records on first open.

Then query known chats anytime:

```elixir
Hotline.ChatRegistry.list()          # all known chats
Hotline.ChatRegistry.get(7644580464) # lookup by chat_id
Hotline.ChatRegistry.count()         # total count
```

## Conversation Flows

Build multi-step conversations with the Flow DSL. Define steps declaratively, handle input with pattern matching, and let the Engine manage state per chat.

### Defining a Flow

```elixir
defmodule MyBot.Flows.Registration do
  use Hotline.Flow

  step :name, prompt: "What's your name?"
  step :email, prompt: fn ctx -> "Thanks #{ctx.data.name}! What's your email?" end
  step :confirm,
    prompt: fn ctx -> "Confirm? Name: #{ctx.data.name}" end,
    keyboard: [[%{text: "Yes", callback_data: "yes"}, %{text: "No", callback_data: "no"}]]

  @impl true
  def handle_input(:name, %{message: %{text: name}}, _ctx) when byte_size(name) >= 2 do
    {:next, store: %{name: name}}
  end
  def handle_input(:name, _, _ctx), do: {:retry, "Name must be at least 2 characters."}

  def handle_input(:email, %{message: %{text: email}}, _ctx) do
    {:next, store: %{email: email}}
  end

  def handle_input(:confirm, %{callback_query: %{data: "yes"}}, _ctx), do: :done
  def handle_input(:confirm, %{callback_query: %{data: "no"}}, _ctx), do: {:goto, :name, reset: true}
  def handle_input(:confirm, _, _ctx), do: {:retry, "Use the buttons."}

  @impl true
  def on_done(ctx) do
    Hotline.send_message(%{chat_id: ctx.chat_id, text: "Registered: #{ctx.data.name}"})
  end
end
```

`handle_input/3` return values control the flow:

| Return | Effect |
|--------|--------|
| `{:next, store: %{k: v}}` | Merge data and advance to next step |
| `:next` | Advance without storing data |
| `{:goto, :step}` | Jump to a named step |
| `{:goto, :step, reset: true}` | Jump and clear accumulated data |
| `{:retry, "message"}` | Stay on current step, send error message |
| `:done` / `{:done, result}` | Complete the flow |
| `:cancel` | Cancel the flow (runs `on_cancel/1`) |

`prompt:` and `keyboard:` accept a literal, any expression (interpolated strings,
module attributes, function calls), or a 1-arity function of the flow context.

### Running Flows

Add `Hotline.Flow.Engine` to your supervision tree before the bots that use it,
and pass it to the bot with `flow_engine:`:

```elixir
children = [
  {Hotline.Flow.Engine, []},
  {MyBot, []},
  {Hotline.Poller, []}
]
```

```elixir
defmodule MyBot do
  use Hotline.Bot, flow_engine: Hotline.Flow.Engine

  command "/register" do
    Hotline.Flow.Engine.start_flow(chat_id, MyBot.Flows.Registration)
  end

  command "/cancel" do
    Hotline.Flow.Engine.cancel_flow(chat_id)
  end

  on :message do
    Hotline.send_message(%{chat_id: chat_id, text: "Try /register or /help"})
  end
end
```

After the allow-list check, the bot hands every update to
`Hotline.Flow.Engine.dispatch/2` first. While a chat has an active flow, the flow
consumes its messages and button presses and the bot's own handlers do not run.
Commands (text starting with `/`) are never consumed by a flow, so `/cancel` always
reaches the bot. Without `flow_engine:`, call `Hotline.Flow.Engine.dispatch/2`
from your own `handle_update/2`.

Prompts and `on_done/1`/`on_cancel/1` run in the bot process that handled the
update, never inside the Engine. Flows idle for longer than `flow_ttl` (default
24 hours) expire and run `on_cancel/1`; set `{Hotline.Flow.Engine, flow_ttl: :infinity}`
to keep them forever.

### Inline Keyboards in Flows

Pass `keyboard:` to any step to send inline buttons with the prompt:

```elixir
step :rating,
  prompt: "Rate your experience:",
  keyboard: [
    [%{text: "1", callback_data: "1"}, %{text: "2", callback_data: "2"},
     %{text: "3", callback_data: "3"}, %{text: "4", callback_data: "4"},
     %{text: "5", callback_data: "5"}]
  ]

def handle_input(:rating, %{callback_query: %{data: rating}}, _ctx) do
  {:next, store: %{rating: String.to_integer(rating)}}
end
```

## Webhooks

Use `Hotline.Webhook` as a Plug, or deploy standalone with Bandit. Bandit is not a
Hotline dependency, so add `{:bandit, "~> 1.0"}` to your deps:

```elixir
children = [
  {MyBot, []},
  {Bandit, plug: Hotline.Webhook.Router, port: 4000}
]
```

The webhook requires the `secret_token` you passed to `setWebhook`, sent by Telegram
in the `X-Telegram-Bot-Api-Secret-Token` header and compared in constant time:

```elixir
Hotline.set_webhook(%{url: "https://example.com/webhook", secret_token: secret})

config :hotline,
  webhook_secret: System.fetch_env!("TG_WEBHOOK_SECRET")
```

If `:webhook_secret` is unset (or empty), every request gets `401` and an error is
logged: bot allow-lists trust the sender id in the update, so an unauthenticated
webhook would let anyone impersonate an allowed user. To accept unauthenticated
requests anyway (e.g. a proxy authenticates them), set `webhook_secret: :disabled`.
Bodies over 1 MB are rejected with `413` and malformed updates with `400`.

## Sending Files

```elixir
# From a file path
Hotline.send_photo(%{chat_id: chat_id, photo: {:file, "/path/to/photo.jpg"}})

# From binary content
Hotline.send_document(%{chat_id: chat_id, document: {:file_content, pdf_binary, "report.pdf"}})
```

## Telemetry

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:hotline, :request, :start]` | `system_time` | `method`, `params` |
| `[:hotline, :request, :stop]` | `duration` | `method`, `params`, `result` (`:ok`/`:error`), `error` |
| `[:hotline, :update, :received]` | | `update_id` |
| `[:hotline, :update, :rejected]` | | `bot`, `sender_id`, `update_id` |
| `[:hotline, :poller, :error]` | `backoff_ms` | `error` |

`params` has file contents replaced by their file names but still contains message
text and chat ids, so avoid logging it verbatim.

## HTTP Client Behaviour

- Only connection-refused errors are retried (the request never reached Telegram).
  Timeouts, 429 and 5xx responses are returned as `{:error, %Hotline.Error{}}`, so
  `sendMessage` is never sent twice; use `Hotline.Error.retry_after/1` for 429s.
- `getUpdates` gets a receive timeout of its long-poll `timeout` plus 10 seconds.
- Pass extra Req options per call with `req_options:`, e.g.
  `Hotline.send_message(params, req_options: [receive_timeout: 5_000])`.
- The bot token is redacted from every `Hotline.Error` message.

## Types

Parsed types keep fields Hotline doesn't model yet in `extra`, a map with the raw
string keys, e.g. `message.extra["voice"]` or `update.extra["business_message"]`.

## Code Generator (maintainers)

`priv/generator/generate.exs` regenerates type modules and a `Hotline.GeneratedAPI`
module from a pinned, checksummed copy of the
[Bot API spec](https://github.com/PaulSonOfLars/telegram-bot-api-spec). It runs
inside the hotline repository only (`mix hotline.gen`) and is not shipped in the
Hex package. Set `HOTLINE_GEN_OUT` to write somewhere other than `lib/hotline`;
hand-written seed types are never overwritten.

## Examples

See the [`examples/`](https://github.com/nyo16/hotline/tree/master/examples) directory:

| Example | Description |
|---------|-------------|
| [`dsl_bot.exs`](https://github.com/nyo16/hotline/blob/master/examples/dsl_bot.exs) | Declarative bot using `command` and `on` macros |
| [`echo_bot.exs`](https://github.com/nyo16/hotline/blob/master/examples/echo_bot.exs) | Echoes back whatever the user sends |
| [`greeter_bot.exs`](https://github.com/nyo16/hotline/blob/master/examples/greeter_bot.exs) | Handles `/start`, `/help`, `/ping`, `/whoami` commands |
| [`flow_bot.exs`](https://github.com/nyo16/hotline/blob/master/examples/flow_bot.exs) | Multi-step flows: registration, feedback, and settings |
| [`stream_logger.exs`](https://github.com/nyo16/hotline/blob/master/examples/stream_logger.exs) | Logs incoming updates to the console via streaming |
| [`broadway_pipeline.exs`](https://github.com/nyo16/hotline/blob/master/examples/broadway_pipeline.exs) | Process updates through a Broadway pipeline |

Run any example:

```sh
HOTLINE_TOKEN="your-bot-token" mix run examples/echo_bot.exs
```

## License

[Apache License 2.0](LICENSE)
