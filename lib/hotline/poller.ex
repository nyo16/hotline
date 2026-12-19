defmodule Hotline.Poller do
  @moduledoc """
  GenServer that long-polls `getUpdates` and broadcasts each update on the
  node-local `"hotline:updates"` PubSub topic as `{:hotline_update, update}`.

  ## Supervision order

  Start the Poller as the **last** child, after your Bots, `Hotline.ChatRegistry`
  and `Hotline.Flow.Engine`:

      children = [
        Hotline.ChatRegistry,
        Hotline.Flow.Engine,
        MyBot,
        Hotline.Poller
      ]

  The first `getUpdates` returns the backlog Telegram kept while the app was down,
  and an update broadcast before its subscribers exist is lost. Starting last also
  means the Poller stops first on shutdown, so it never confirms updates nobody
  receives.

  ## Delivery semantics

  Delivery is at-least-once. The offset lives in memory and a batch is only
  confirmed to Telegram by the next `getUpdates`, so a restart may redeliver the
  last batch.

  ## Errors

  The long-poll HTTP receive timeout is derived from `:timeout` by
  `Hotline.Client`. On a failed poll the Poller backs off:

    * 409 conflict (another `getUpdates` consumer is running): 5 s
    * 429 rate limit: the server's `retry_after`
    * any other error: exponential, 1 s, 2 s, 4 s, ... capped at 60 s, reset
      after the next successful poll

  Entering the error state logs an error and recovering logs at info level;
  individual retries are not logged. Every failed poll emits
  `[:hotline, :poller, :error]` with `%{backoff_ms: integer}` measurements and
  `%{error: Hotline.Error.t()}` metadata.
  """

  use GenServer

  require Logger

  alias Hotline.{Client, Config, Error, Types.Update}

  @default_timeout 30
  @max_backoff_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @impl true
  def init(opts) do
    state = %{
      offset: 0,
      token: Config.token!(opts),
      base_url: Config.base_url(opts),
      timeout: opts[:timeout] || @default_timeout,
      allowed_updates: opts[:allowed_updates],
      poll_interval: opts[:poll_interval] || 0,
      # Injectable client boundary (defaults to Client.request/3) so tests can
      # stub getUpdates without making live Telegram calls.
      request_fun: opts[:request_fun] || (&Client.request/3),
      # Consecutive failed polls; drives the exponential backoff and the
      # enter/recover log transitions.
      errors: 0
    }

    send(self(), :poll)
    {:ok, state}
  end

  @impl true
  def handle_info(:poll, state) do
    params =
      %{offset: state.offset, timeout: state.timeout}
      |> maybe_put(:allowed_updates, state.allowed_updates)

    opts = [token: state.token, base_url: state.base_url]

    case state.request_fun.("getUpdates", params, opts) do
      {:ok, updates} when is_list(updates) ->
        handle_updates(updates, state)

      {:error, %Error{} = error} ->
        handle_poll_error(error, state)
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Redact the bot token from SASL crash reports and :sys.get_status/1 output.
  # OTP dumps process state on any crash; without this the full Telegram token
  # would be written to logs/aggregators.
  @impl true
  def format_status(status) do
    case status do
      %{state: %{token: _} = state} -> %{status | state: %{state | token: "[REDACTED]"}}
      _ -> status
    end
  end

  defp handle_updates(updates, state) do
    parsed = Enum.map(updates, &Update.parse/1)

    # Single node-local topic: ChatRegistry and every Bot subscribe to
    # "hotline:updates". There is no per-chat or per-bot topic partitioning, so every
    # subscriber receives every update and must ignore the ones it doesn't handle.
    # Consequently anything broadcasting here (including tests) can cross-talk with
    # other subscribers — which is why poller_test.exs must stay `async: false`.
    for update <- parsed do
      :telemetry.execute([:hotline, :update, :received], %{}, %{update_id: update.update_id})

      Phoenix.PubSub.local_broadcast(
        Hotline.PubSub,
        "hotline:updates",
        {:hotline_update, update}
      )
    end

    new_offset =
      case parsed do
        [] -> state.offset
        _ -> List.last(parsed).update_id + 1
      end

    if state.errors > 0 do
      Logger.info("Hotline.Poller recovered after #{state.errors} failed poll(s)")
    end

    schedule_poll(state.poll_interval)
    {:noreply, %{state | offset: new_offset, errors: 0}}
  end

  defp handle_poll_error(%Error{} = error, state) do
    errors = state.errors + 1
    backoff = backoff_ms(error, errors)

    if state.errors == 0 do
      Logger.error(
        "Hotline.Poller getUpdates failed, retrying with backoff: " <> Exception.message(error)
      )
    end

    :telemetry.execute([:hotline, :poller, :error], %{backoff_ms: backoff}, %{error: error})

    schedule_poll(backoff)
    {:noreply, %{state | errors: errors}}
  end

  @doc false
  # Backoff before the next poll, given the number of consecutive failed polls
  # (including this one): 5s on a 409 conflict (another getUpdates consumer is
  # running), the server's `retry_after` on a 429, else 1s doubling per
  # consecutive failure, capped at 60s.
  @spec backoff_ms(Error.t(), pos_integer()) :: non_neg_integer()
  def backoff_ms(%Error{code: 409}, _errors), do: 5_000

  def backoff_ms(%Error{} = error, errors) when is_integer(errors) and errors > 0 do
    case Error.retry_after(error) do
      nil -> min(1_000 * Integer.pow(2, min(errors - 1, 6)), @max_backoff_ms)
      seconds -> seconds * 1_000
    end
  end

  defp schedule_poll(interval) do
    Process.send_after(self(), :poll, interval)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
