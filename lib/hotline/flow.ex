defmodule Hotline.Flow do
  @moduledoc """
  DSL and behaviour for building multi-step conversation flows.

  A flow is a module that declares a sequence of steps. Each step has a prompt
  (sent to the user) and the module implements `handle_input/3` to process
  responses and control transitions.

  ## Example

      defmodule MyBot.Flows.Registration do
        use Hotline.Flow

        step :name, prompt: "What's your name?"
        step :email, prompt: fn ctx -> "Thanks \#{ctx.data.name}! What's your email?" end
        step :confirm,
          prompt: fn ctx ->
            "Confirm?\\nName: \#{ctx.data.name}\\nEmail: \#{ctx.data[:email] || "skipped"}"
          end,
          keyboard: [[%{text: "Yes", callback_data: "yes"}, %{text: "No", callback_data: "no"}]]

        @impl true
        def handle_input(:name, %{message: %{text: name}}, _ctx) when byte_size(name) >= 2 do
          {:next, store: %{name: name}}
        end
        def handle_input(:name, _, _ctx), do: {:retry, "Name must be at least 2 characters."}

        def handle_input(:email, %{message: %{text: "skip"}}, _ctx), do: {:next, store: %{email: nil}}
        def handle_input(:email, %{message: %{text: email}}, _ctx) do
          if String.contains?(email, "@"),
            do: {:next, store: %{email: email}},
            else: {:retry, "Invalid email. Try again or send \\"skip\\"."}
        end

        def handle_input(:confirm, %{callback_query: %{data: "yes"}}, _ctx), do: :done
        def handle_input(:confirm, %{callback_query: %{data: "no"}}, _ctx), do: {:goto, :name, reset: true}
        def handle_input(:confirm, _, _ctx), do: {:retry, "Use the buttons above."}
      end

  ## Return Values

  `handle_input/3` must return one of:

    * `:next` — advance to the next step in sequence
    * `{:next, store: %{key: value}}` — merge data, then advance
    * `{:goto, step}` — jump to a named step
    * `{:goto, step, reset: true}` — jump and clear accumulated data
    * `{:retry, message}` — stay on the current step, send error message
    * `:done` — complete the flow
    * `{:done, result}` — complete with a result value
    * `:cancel` — cancel the flow

  ## Optional Callbacks

    * `on_done/1` — called when the flow completes (receives the final context)
    * `on_cancel/1` — called when the flow is cancelled: via
      `Hotline.Flow.Engine.cancel_flow/2`, by `handle_input/3` returning
      `:cancel`, when `handle_input/3` crashes, or when the flow expires

  `Hotline.Flow.Engine` runs both in the process that drove the transition
  (the Bot, for dispatched updates); expiry runs `on_cancel/1` in a task.

  ## Running Flows

  Use `Hotline.Flow.Engine` to manage active flows. See `Hotline.Flow.Runner`
  for the pure execution logic.

  Commands (message text starting with `/`) are not routed to flows by
  `Hotline.Flow.Engine.dispatch/2`, so `handle_input/3` never sees them.
  """

  alias Hotline.Flow.Context

  @type step_result ::
          :next
          | {:next, [{:store, map()}]}
          | {:goto, atom()}
          | {:goto, atom(), keyword()}
          | {:retry, String.t()}
          | :done
          | {:done, term()}
          | :cancel

  @callback handle_input(step :: atom(), update :: map(), ctx :: Context.t()) :: step_result()
  @callback on_done(ctx :: Context.t()) :: any()
  @callback on_cancel(ctx :: Context.t()) :: any()

  @optional_callbacks on_done: 1, on_cancel: 1

  defmacro __using__(_opts) do
    quote do
      @behaviour Hotline.Flow
      Module.register_attribute(__MODULE__, :hotline_step_names, accumulate: true)
      @before_compile Hotline.Flow
      import Hotline.Flow, only: [step: 1, step: 2]
    end
  end

  @doc """
  Declare a step in the flow.

  ## Options

    * `:prompt` — a string or `fn ctx -> string end` sent to the user when entering the step
    * `:keyboard` — inline keyboard markup (list of button rows), or `fn ctx -> rows end`,
      sent with the prompt

  Any expression works, including interpolated strings, module attributes and
  function calls. When it evaluates to a 1-arity function, that function is
  called with the flow context; otherwise the value is used as is.
  """
  defmacro step(name, opts \\ []) do
    prompt_clause = build_step_clause(:__prompt__, name, Keyword.get(opts, :prompt))
    keyboard_clause = build_step_clause(:__keyboard__, name, Keyword.get(opts, :keyboard))

    quote do
      @hotline_step_names unquote(name)
      unquote(prompt_clause)
      unquote(keyboard_clause)
    end
  end

  defp build_step_clause(_fun, _name, nil), do: nil

  defp build_step_clause(fun, name, value) when is_binary(value) or is_list(value) do
    quote do
      def unquote(fun)(unquote(name), _flow_ctx), do: unquote(value)
    end
  end

  # A map literal (e.g. `keyboard: %{...}` instead of a list of rows) would
  # otherwise fall through to the fn-call clause below and crash at runtime with
  # BadFunctionError. Reject it at compile time with an actionable message.
  defp build_step_clause(fun, name, {:%{}, _, _} = map_ast) do
    opt = fun |> Atom.to_string() |> String.trim("_")

    hint =
      if opt == "keyboard",
        do: " Keyboards are a list of button rows: [[%{text: ..., callback_data: ...}]].",
        else: ""

    raise ArgumentError,
          "step #{inspect(name)}: `#{opt}:` got a map (#{Macro.to_string(map_ast)}), " <>
            "which is not valid — expected a string, a list, or a fn/1.#{hint}"
  end

  defp build_step_clause(fun, name, {kind, _, _} = fn_ast) when kind in [:fn, :&] do
    quote do
      def unquote(fun)(unquote(name), flow_ctx), do: unquote(fn_ast).(flow_ctx)
    end
  end

  # Any other expression (interpolated string, `@attr`, sigil, function call) may
  # evaluate to a value or to a fn/1, so decide at runtime.
  defp build_step_clause(fun, name, expr) do
    quote do
      def unquote(fun)(unquote(name), flow_ctx),
        do: Hotline.Flow.__resolve__(unquote(expr), flow_ctx)
    end
  end

  @doc false
  def __resolve__(fun, ctx) when is_function(fun, 1), do: fun.(ctx)
  def __resolve__(value, _ctx), do: value

  defmacro __before_compile__(env) do
    step_names = Module.get_attribute(env.module, :hotline_step_names) |> Enum.reverse()

    has_on_done = Module.defines?(env.module, {:on_done, 1})
    has_on_cancel = Module.defines?(env.module, {:on_cancel, 1})

    quote do
      def __steps__, do: unquote(step_names)

      def __prompt__(_step, _flow_ctx), do: nil
      def __keyboard__(_step, _flow_ctx), do: nil

      unquote(
        unless has_on_done do
          quote do
            def on_done(_ctx), do: :ok
            defoverridable on_done: 1
          end
        end
      )

      unquote(
        unless has_on_cancel do
          quote do
            def on_cancel(_ctx), do: :ok
            defoverridable on_cancel: 1
          end
        end
      )
    end
  end
end
