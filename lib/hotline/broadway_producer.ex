if Code.ensure_loaded?(Broadway) do
  defmodule Hotline.BroadwayProducer do
    @moduledoc """
    Broadway producer for Telegram updates.

    Only available when Broadway is loaded.

    Usage:

        defmodule MyPipeline do
          use Broadway

          def start_link(_opts) do
            Broadway.start_link(__MODULE__,
              name: __MODULE__,
              producer: [
                module: {Hotline.BroadwayProducer, [token: "your-token"]}
              ],
              processors: [default: [concurrency: 5]]
            )
          end

          @impl true
          def handle_message(_processor, message, _context) do
            IO.inspect(message.data)
            message
          end
        end

    Each message's `data` is a `Hotline.Types.Update`.

    ## Options

      * `:token` - the bot token, resolved through `Hotline.Config` when omitted
      * `:base_url` - the Telegram API base URL, resolved through `Hotline.Config`
      * `:timeout` - the `getUpdates` long-poll timeout in seconds (default `30`)

    `getUpdates` runs in a task under `Hotline.TaskSupervisor`, one request at a
    time, so the producer stays responsive while a long poll is open. Each request
    asks for at most 100 updates (Telegram's limit). A failed request or an empty
    batch is retried after 1 s.

    Delivery is at-least-once: the offset lives in memory and is only confirmed to
    Telegram by the next `getUpdates`, so a restart may redeliver the last batch.
    """

    use GenStage

    alias Hotline.{Client, Config, Types.Update}

    @default_timeout 30
    @max_limit 100
    @retry_ms 1_000

    def start_link(opts) do
      GenStage.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      token = Config.token!(opts)

      state = %{
        offset: 0,
        # A closure instead of the plain token: process state is dumped by
        # :sys.get_status/1 and crash reports, and a fun prints as #Function<...>.
        # Under Broadway the callback module is Broadway's ProducerStage, which
        # has no format_status/1 we could hook into.
        token_fun: fn -> token end,
        base_url: Config.base_url(opts),
        timeout: opts[:timeout] || @default_timeout,
        # Injectable client boundary (defaults to Client.request/3) so tests can
        # stub getUpdates without making live Telegram calls.
        request_fun: opts[:request_fun] || (&Client.request/3),
        demand: 0,
        # Monitor ref of the in-flight getUpdates task; at most one at a time.
        fetch_ref: nil
      }

      {:producer, state}
    end

    @impl true
    def handle_demand(demand, state) do
      {:noreply, [], maybe_fetch(%{state | demand: state.demand + demand})}
    end

    @impl true
    def handle_info({ref, result}, %{fetch_ref: ref} = state) do
      Process.demonitor(ref, [:flush])
      handle_result(result, %{state | fetch_ref: nil})
    end

    def handle_info({:DOWN, ref, :process, _pid, _reason}, %{fetch_ref: ref} = state) do
      schedule_fetch()
      {:noreply, [], %{state | fetch_ref: nil}}
    end

    def handle_info(:fetch, state) do
      {:noreply, [], maybe_fetch(state)}
    end

    def handle_info(_msg, state), do: {:noreply, [], state}

    defp handle_result({:ok, [_ | _] = updates}, state) do
      parsed = Enum.map(updates, &Update.parse/1)

      messages =
        Enum.map(parsed, fn update ->
          %Broadway.Message{
            data: update,
            acknowledger: {__MODULE__, :ack_id, :ack_data}
          }
        end)

      state = %{
        state
        | offset: List.last(parsed).update_id + 1,
          demand: max(0, state.demand - length(messages))
      }

      # Consumers only send new demand once they have processed enough of what
      # they asked for, so leftover demand must be served without waiting for it.
      {:noreply, messages, maybe_fetch(state)}
    end

    defp handle_result(_empty_or_error, state) do
      schedule_fetch()
      {:noreply, [], state}
    end

    defp maybe_fetch(%{demand: 0} = state), do: state
    defp maybe_fetch(%{fetch_ref: ref} = state) when ref != nil, do: state

    defp maybe_fetch(state) do
      params = %{
        offset: state.offset,
        timeout: state.timeout,
        limit: min(state.demand, @max_limit)
      }

      %{request_fun: request_fun, token_fun: token_fun, base_url: base_url} = state

      task =
        Task.Supervisor.async_nolink(Hotline.TaskSupervisor, fn ->
          request_fun.("getUpdates", params, token: token_fun.(), base_url: base_url)
        end)

      %{state | fetch_ref: task.ref}
    end

    defp schedule_fetch, do: Process.send_after(self(), :fetch, @retry_ms)

    def ack(_ack_ref, _successful, _failed), do: :ok
  end
end
