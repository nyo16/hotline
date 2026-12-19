defmodule Hotline.Flow.Engine do
  @moduledoc """
  GenServer that tracks the active conversation flow per chat.

  The Engine owns flow state only. It never subscribes to updates and never
  does I/O itself: every public call returns the effects of the transition to
  the **calling process**, which runs them (prompt sends, callback-query
  answers, `on_done/1`/`on_cancel/1`) in order before the call returns. A slow
  Telegram request therefore only blocks the chat that caused it, never the
  Engine or other chats' flows.

  ## Supervision Tree

  Start the Engine before the bots that use it, and the Poller last so every
  subscriber is running before the first update is fetched:

      children = [
        {Hotline.Flow.Engine, []},
        {MyBot, []},
        {Hotline.Poller, []}
      ]

  ### Options

    * `:name` — registered name (default `Hotline.Flow.Engine`)
    * `:flow_ttl` — idle time in ms after which a flow expires and its
      `on_cancel/1` runs (default 24 hours, `:infinity` disables expiry). Any
      handled update or a (re)start counts as activity.
    * `:sweep_interval` — how often, in ms, expired flows are swept (default
      1 minute)
    * `:sender` / `:answer_callback` — 2-arity functions used to send messages
      and answer callback queries (default `Hotline.send_message/2` and
      `Hotline.answer_callback_query/2`); they receive the Engine's start
      options as the second argument

  ## Starting Flows

      # From a Bot's handle_update/2:
      def handle_update(%{message: %{text: "/register", chat: %{id: chat_id}}}, state) do
        Hotline.Flow.Engine.start_flow(chat_id, MyBot.Flows.Registration)
        {:noreply, state}
      end

  ## Integration with Bots

  Pass the Engine to `use Hotline.Bot` and the Bot routes every allowed update
  through `dispatch/2` first. Updates claimed by an active flow skip the Bot's
  own `command`/`on`/`handle_update` dispatch:

      defmodule MyBot do
        use Hotline.Bot, flow_engine: Hotline.Flow.Engine
      end

  Commands (message text starting with `/`) are never consumed by a flow, so a
  bot's `/cancel` command can call `cancel_flow/2` mid-flow.

  ## Manual Routing

  Without the `flow_engine:` option, call `dispatch/2` from your own
  `handle_update/2`:

      def handle_update(update, state) do
        case Hotline.Flow.Engine.dispatch(update) do
          :handled -> :ok
          :ignored -> handle_normally(update)
        end

        {:noreply, state}
      end

  ## Testing

  Inject a `:sender` function to capture messages in tests. It runs in the
  process that called `start_flow/4`, `dispatch/2` or `cancel_flow/2`:

      test_pid = self()
      sender = fn params, _opts -> send(test_pid, {:sent, params}); {:ok, %{}} end
      {:ok, engine} = Engine.start_link(sender: sender, name: :test_engine)
  """

  use GenServer

  require Logger

  alias Hotline.Flow.Runner

  @default_flow_ttl :timer.hours(24)
  @default_sweep_interval :timer.minutes(1)

  def start_link(opts \\ []) do
    name = opts[:name] || __MODULE__
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Start a flow for a chat and send its first prompt from the calling process.

  Returns `{:error, :flow_active}` if one is already running, or
  `{:error, :flow_start_failed}` if the `flow_module` raises while starting
  (e.g. a module that does not `use Hotline.Flow`). A failed start never
  crashes the Engine, so other chats' in-flight flows are unaffected.
  """
  @spec start_flow(integer(), module(), map(), GenServer.server()) ::
          :ok | {:error, :flow_active | :flow_start_failed}
  def start_flow(chat_id, flow_module, opts \\ %{}, engine \\ __MODULE__) do
    case GenServer.call(engine, {:start_flow, chat_id, flow_module, opts}) do
      {:ok, exec, effects} -> run_effects(effects, exec)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Route an update to the chat's active flow.

  Returns `:ignored` when the update has no chat, the chat has no active flow,
  or the update is a command (message text starting with `/`). Otherwise the
  flow handles it, its effects run in the calling process, and `:handled` is
  returned.
  """
  @spec dispatch(map(), GenServer.server()) :: :handled | :ignored
  def dispatch(update, engine \\ __MODULE__) do
    with false <- command?(update),
         chat_id when chat_id != nil <- extract_chat_id(update),
         {:handled, exec, effects} <- GenServer.call(engine, {:dispatch, chat_id, update}) do
      run_effects(effects, exec)
      :handled
    else
      _ignored -> :ignored
    end
  end

  @doc "Cancel the active flow for a chat; `on_cancel/1` runs in the calling process."
  @spec cancel_flow(integer(), GenServer.server()) :: :ok | {:error, :no_flow}
  def cancel_flow(chat_id, engine \\ __MODULE__) do
    case GenServer.call(engine, {:cancel_flow, chat_id}) do
      {:ok, exec, effects} -> run_effects(effects, exec)
      {:error, :no_flow} = error -> error
    end
  end

  @doc "Check if a chat has an active flow."
  @spec active_flow?(integer(), GenServer.server()) :: boolean()
  def active_flow?(chat_id, engine \\ __MODULE__) do
    GenServer.call(engine, {:active_flow?, chat_id})
  end

  # Server

  @impl true
  def init(opts) do
    state = %{
      # chat_id => {Context.t(), last_activity_ms}
      flows: %{},
      opts: opts,
      sender: opts[:sender] || (&Hotline.send_message/2),
      answer_callback: opts[:answer_callback] || (&Hotline.answer_callback_query/2),
      flow_ttl: Keyword.get(opts, :flow_ttl, @default_flow_ttl),
      sweep_interval: Keyword.get(opts, :sweep_interval, @default_sweep_interval),
      sweep_timer: nil
    }

    {:ok, schedule_sweep(state)}
  end

  @impl true
  def handle_call({:start_flow, chat_id, flow_module, flow_opts}, _from, state) do
    if Map.has_key?(state.flows, chat_id) do
      {:reply, {:error, :flow_active}, state}
    else
      # A misconfigured flow_module must not crash the Engine and drop every other
      # chat's flow state. Degrade to {:error, _} with the existing state intact.
      case safe_start(flow_module, chat_id, flow_opts) do
        {:ok, ctx, effects} ->
          {:reply, {:ok, exec(state), effects}, put_or_remove_flow(state, chat_id, ctx, effects)}

        {:error, :flow_start_failed} = error ->
          {:reply, error, state}
      end
    end
  end

  def handle_call({:dispatch, chat_id, update}, _from, state) do
    case Map.fetch(state.flows, chat_id) do
      :error ->
        {:reply, :ignored, state}

      {:ok, {ctx, _last_activity}} ->
        {new_ctx, effects} = safe_handle_update(ctx, update)
        state = put_or_remove_flow(state, chat_id, new_ctx, effects)
        # Answer callback queries first to remove the client's loading spinner.
        {:reply, {:handled, exec(state), maybe_answer_callback(update, effects)}, state}
    end
  end

  def handle_call({:cancel_flow, chat_id}, _from, state) do
    case Map.pop(state.flows, chat_id) do
      {nil, _flows} ->
        {:reply, {:error, :no_flow}, state}

      {{ctx, _last_activity}, flows} ->
        {:reply, {:ok, exec(state), [{:cancel, ctx}]}, %{state | flows: flows}}
    end
  end

  def handle_call({:active_flow?, chat_id}, _from, state) do
    {:reply, Map.has_key?(state.flows, chat_id), state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = now_ms()

    {expired, live} =
      Map.split_with(state.flows, fn {_chat_id, {_ctx, last_activity}} ->
        expired?(last_activity, now, state.flow_ttl)
      end)

    # on_cancel is user code that may do I/O; run it outside the Engine.
    for {chat_id, {ctx, _last_activity}} <- expired do
      Logger.debug("Flow #{inspect(ctx.flow_module)} for chat #{chat_id} expired")

      {:ok, _pid} =
        Task.Supervisor.start_child(Hotline.TaskSupervisor, fn ->
          safe_callback(ctx, :on_cancel)
        end)
    end

    {:noreply, schedule_sweep(%{state | flows: live})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Redact the bot token (carried in :opts and threaded to the sender) from SASL
  # crash reports and :sys.get_status/1 output.
  @impl true
  def format_status(status) do
    case status do
      %{state: %{opts: opts} = state} -> %{status | state: %{state | opts: redact_token(opts)}}
      _ -> status
    end
  end

  defp redact_token(opts) when is_list(opts) do
    if Keyword.has_key?(opts, :token), do: Keyword.put(opts, :token, "[REDACTED]"), else: opts
  end

  defp redact_token(opts), do: opts

  # Server helpers

  defp exec(state),
    do: %{sender: state.sender, answer_callback: state.answer_callback, opts: state.opts}

  defp put_or_remove_flow(state, chat_id, ctx, effects) do
    terminal? =
      Enum.any?(effects, fn
        {:done, _} -> true
        {:cancel, _} -> true
        _ -> false
      end)

    if terminal? do
      %{state | flows: Map.delete(state.flows, chat_id)}
    else
      %{state | flows: Map.put(state.flows, chat_id, {ctx, now_ms()})}
    end
  end

  defp maybe_answer_callback(update, effects) do
    case Map.get(update, :callback_query) do
      %{id: id} when id != nil -> [{:answer_callback, id} | effects]
      _ -> effects
    end
  end

  # Isolation boundary around user code (handle_input/3, prompt functions): any
  # raise, exit or throw cancels only this chat's flow instead of crashing the
  # Engine and dropping every chat's state. The resulting {:cancel, ctx} effect
  # makes the caller run on_cancel/1 exactly once.
  defp safe_handle_update(ctx, update) do
    Runner.handle_update(ctx, update)
  catch
    kind, reason ->
      Logger.warning(
        "Flow #{inspect(ctx.flow_module)} crashed on step #{inspect(ctx.step)} for chat #{ctx.chat_id}: " <>
          Exception.format_banner(kind, reason, __STACKTRACE__)
      )

      {ctx, [{:cancel, ctx}]}
  end

  defp safe_start(flow_module, chat_id, flow_opts) do
    {ctx, effects} = Runner.start(flow_module, chat_id, flow_opts)
    {:ok, ctx, effects}
  catch
    kind, reason ->
      Logger.warning(
        "Flow #{inspect(flow_module)} failed to start for chat #{chat_id}: " <>
          Exception.format_banner(kind, reason, __STACKTRACE__)
      )

      {:error, :flow_start_failed}
  end

  defp schedule_sweep(%{flow_ttl: :infinity} = state), do: state

  defp schedule_sweep(state) do
    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
    %{state | sweep_timer: Process.send_after(self(), :sweep, state.sweep_interval)}
  end

  defp expired?(_last_activity, _now, :infinity), do: false
  defp expired?(last_activity, now, ttl), do: now - last_activity >= ttl

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Client-side effect execution. Each effect is isolated so one failure (a
  # raising sender or callback) does not stop the effects after it.

  defp run_effects(effects, exec) do
    Enum.each(effects, &run_effect(&1, exec))
  end

  defp run_effect({:answer_callback, id}, exec), do: safe_answer_callback(id, exec)

  defp run_effect({:send_message, chat_id, text, nil}, exec),
    do: safe_send(exec, %{chat_id: chat_id, text: text})

  defp run_effect({:send_message, chat_id, text, keyboard}, exec),
    do:
      safe_send(exec, %{chat_id: chat_id, text: text, reply_markup: %{inline_keyboard: keyboard}})

  defp run_effect({:done, ctx}, _exec), do: safe_callback(ctx, :on_done)
  defp run_effect({:cancel, ctx}, _exec), do: safe_callback(ctx, :on_cancel)

  defp safe_send(exec, params) do
    exec.sender.(params, exec.opts)
  rescue
    e ->
      Logger.warning(
        "Flow send_message failed for chat #{params[:chat_id]}: #{Exception.message(e)}"
      )

      :ok
  end

  defp safe_callback(%{flow_module: module} = ctx, function) do
    if function_exported?(module, function, 1), do: apply(module, function, [ctx])
  rescue
    e ->
      Logger.warning(
        "Flow callback #{function} failed for chat #{ctx.chat_id}: #{Exception.message(e)}"
      )
  end

  defp safe_answer_callback(id, exec) do
    exec.answer_callback.(%{callback_query_id: id}, exec.opts)
  rescue
    e ->
      Logger.warning("Failed to answer callback query: #{Exception.message(e)}")
      :ok
  end

  defp command?(%{message: %{text: "/" <> _}}), do: true
  defp command?(_update), do: false

  @doc false
  def extract_chat_id(%{message: %{chat: %{id: id}}}), do: id
  def extract_chat_id(%{callback_query: %{message: %{chat: %{id: id}}}}), do: id
  def extract_chat_id(%{edited_message: %{chat: %{id: id}}}), do: id
  def extract_chat_id(_), do: nil
end
