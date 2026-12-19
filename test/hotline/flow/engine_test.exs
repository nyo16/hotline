defmodule Hotline.Flow.EngineTest do
  use ExUnit.Case, async: true

  alias Hotline.Flow.Engine

  # Test flow modules

  defmodule TestRegistration do
    use Hotline.Flow

    step(:name, prompt: "What's your name?")
    step(:confirm, prompt: "Confirm?")

    @impl true
    def handle_input(:name, %{message: %{text: name}}, _ctx) when byte_size(name) >= 2 do
      {:next, store: %{name: name}}
    end

    def handle_input(:name, _, _ctx), do: {:retry, "Too short."}
    def handle_input(:confirm, %{message: %{text: "yes"}}, _ctx), do: :done
    def handle_input(:confirm, _, _ctx), do: {:retry, "Say yes."}

    @impl true
    def on_done(ctx), do: send(ctx.opts[:test_pid], {:flow_done, ctx.data})
    @impl true
    def on_cancel(ctx), do: send(ctx.opts[:test_pid], :flow_cancelled)
  end

  defmodule CrashingFlow do
    use Hotline.Flow

    step(:boom, prompt: "This will crash.")

    @impl true
    def handle_input(:boom, %{message: %{text: "exit"}}, _ctx), do: exit(:boom)
    def handle_input(:boom, %{message: %{text: "throw"}}, _ctx), do: throw(:boom)
    def handle_input(:boom, _, _ctx), do: raise("boom!")

    @impl true
    def on_cancel(ctx), do: send(ctx.opts[:test_pid], {:on_cancel, ctx.chat_id})
  end

  defmodule CancellingFlow do
    use Hotline.Flow

    step(:ask, prompt: "Continue?")
    step(:last, prompt: "Last step.")

    @impl true
    def handle_input(_step, %{message: %{text: "stop"}}, _ctx), do: :cancel
    def handle_input(_step, _update, _ctx), do: :next

    @impl true
    def on_cancel(ctx), do: send(ctx.opts[:test_pid], {:on_cancel, self(), ctx.chat_id})
  end

  # Intentionally does NOT `use Hotline.Flow`, so it has no __steps__/0 —
  # Runner.start/3 raises UndefinedFunctionError when asked to start it.
  defmodule NotAFlow do
  end

  # Helpers

  defp unique_name, do: :"engine_#{System.unique_integer([:positive])}"

  defp start_engine(opts \\ []) do
    test_pid = self()

    sender = fn params, _opts ->
      send(test_pid, {:sent, params})
      {:ok, %{}}
    end

    answer_callback = fn params, _opts ->
      send(test_pid, {:answered, params})
      {:ok, %{}}
    end

    name = opts[:name] || unique_name()

    # Supervised by the test supervisor, so it is stopped (race-free) when the test ends.
    pid =
      start_supervised!(
        {Engine,
         Keyword.merge([sender: sender, answer_callback: answer_callback, name: name], opts)}
      )

    {pid, name}
  end

  defp msg_update(text, chat_id) do
    %{
      update_id: System.unique_integer([:positive]),
      message: %{text: text, chat: %{id: chat_id}, from: %{id: chat_id}},
      callback_query: nil,
      edited_message: nil
    }
  end

  defp cb_update(data, chat_id) do
    %{
      update_id: System.unique_integer([:positive]),
      message: nil,
      callback_query: %{
        id: "cb_#{System.unique_integer([:positive])}",
        data: data,
        message: %{chat: %{id: chat_id}},
        from: %{id: chat_id}
      },
      edited_message: nil
    }
  end

  # Tests

  describe "start_flow/4" do
    test "starts a flow and sends the first prompt" do
      {_pid, name} = start_engine()

      assert :ok = Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 123, text: "What's your name?"}}
    end

    test "returns error if flow already active" do
      {_pid, name} = start_engine()

      assert :ok = Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert {:error, :flow_active} = Engine.start_flow(123, TestRegistration, %{}, name)
    end

    test "allows different chats to have flows simultaneously" do
      {_pid, name} = start_engine()

      assert :ok = Engine.start_flow(100, TestRegistration, %{test_pid: self()}, name)
      assert :ok = Engine.start_flow(200, TestRegistration, %{test_pid: self()}, name)

      assert_receive {:sent, %{chat_id: 100, text: "What's your name?"}}
      assert_receive {:sent, %{chat_id: 200, text: "What's your name?"}}
    end
  end

  describe "cancel_flow/2" do
    test "cancels an active flow and calls on_cancel" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert :ok = Engine.cancel_flow(123, name)
      assert_receive :flow_cancelled
      refute Engine.active_flow?(123, name)
    end

    test "returns error if no active flow" do
      {_pid, name} = start_engine()
      assert {:error, :no_flow} = Engine.cancel_flow(999, name)
    end
  end

  describe "active_flow?/2" do
    test "returns true when flow is active" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert Engine.active_flow?(123, name)
    end

    test "returns false when no flow" do
      {_pid, name} = start_engine()
      refute Engine.active_flow?(999, name)
    end
  end

  describe "dispatch/2" do
    test "returns :handled for an update in a chat with an active flow" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert :handled = Engine.dispatch(msg_update("hi", 123), name)
    end

    test "returns :ignored for a chat without a flow" do
      {_pid, name} = start_engine()

      assert :ignored = Engine.dispatch(msg_update("hello", 999), name)
      refute_received {:sent, _}
    end

    test "returns :ignored for an update without a chat_id" do
      {_pid, name} = start_engine()

      assert :ignored =
               Engine.dispatch(%{message: nil, callback_query: nil, edited_message: nil}, name)
    end

    test "returns :ignored for commands, leaving the flow on its current step" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{text: "What's your name?"}}

      # A long-enough name would advance the :name step if it reached the flow.
      assert :ignored = Engine.dispatch(msg_update("/cancel", 123), name)
      refute_received {:sent, _}

      # The bot's /cancel command can still cancel the flow.
      assert :ok = Engine.cancel_flow(123, name)
      assert_receive :flow_cancelled
    end

    test "runs sends and callbacks in the calling process" do
      test_pid = self()

      sender = fn params, _opts ->
        send(test_pid, {:sent_from, self(), params[:text]})
        {:ok, %{}}
      end

      {_pid, name} = start_engine(sender: sender)

      Engine.start_flow(123, CancellingFlow, %{test_pid: test_pid}, name)
      assert_received {:sent_from, ^test_pid, "Continue?"}

      assert :handled = Engine.dispatch(msg_update("go", 123), name)
      assert_received {:sent_from, ^test_pid, "Last step."}

      assert :handled = Engine.dispatch(msg_update("stop", 123), name)
      assert_received {:on_cancel, ^test_pid, 123}
    end
  end

  describe "update routing" do
    test "routes text messages to active flow" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 123, text: "What's your name?"}}

      assert :handled = Engine.dispatch(msg_update("Alice", 123), name)
      assert_receive {:sent, %{chat_id: 123, text: "Confirm?"}}
    end

    test "handles retry messages" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 123, text: "What's your name?"}}

      assert :handled = Engine.dispatch(msg_update("A", 123), name)
      assert_receive {:sent, %{chat_id: 123, text: "Too short."}}

      # Still active on same step
      assert Engine.active_flow?(123, name)
    end

    test "routes callback queries to active flow and answers the callback via the injected seam" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, _}

      # Callback queries still reach the flow (though TestRegistration doesn't handle them specially)
      assert :handled = Engine.dispatch(cb_update("some_data", 123), name)

      # The callback is acknowledged through the injected answer_callback double,
      # before the flow's own sends, and before dispatch/2 returns.
      assert {:messages,
              [{:answered, %{callback_query_id: "cb_" <> _}}, {:sent, %{chat_id: 123}}]} =
               Process.info(self(), :messages)
    end
  end

  describe "full flow lifecycle" do
    test "completes a flow from start to done" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{text: "What's your name?"}}

      assert :handled = Engine.dispatch(msg_update("Alice", 123), name)
      assert_receive {:sent, %{text: "Confirm?"}}

      assert :handled = Engine.dispatch(msg_update("yes", 123), name)
      assert_receive {:flow_done, %{name: "Alice"}}

      # Flow should be removed
      refute Engine.active_flow?(123, name)
    end

    test "flow removed after completion" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, _}

      assert :handled = Engine.dispatch(msg_update("Alice", 123), name)
      assert_receive {:sent, _}

      assert :handled = Engine.dispatch(msg_update("yes", 123), name)
      assert_receive {:flow_done, _}

      # Can start a new flow
      assert :ok = Engine.start_flow(123, TestRegistration, %{test_pid: self()}, name)
    end
  end

  describe "on_cancel/1" do
    test "runs when handle_input returns :cancel" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, CancellingFlow, %{test_pid: self()}, name)
      assert :handled = Engine.dispatch(msg_update("stop", 123), name)

      assert_received {:on_cancel, _pid, 123}
      refute Engine.active_flow?(123, name)
    end

    test "runs once when the flow expires after flow_ttl" do
      {pid, name} = start_engine(flow_ttl: 0, sweep_interval: :timer.hours(1))

      Engine.start_flow(123, CancellingFlow, %{test_pid: self()}, name)
      send(pid, :sweep)

      # The sweep has run once the call returns; on_cancel runs in a task.
      refute Engine.active_flow?(123, name)
      assert_receive {:on_cancel, task_pid, 123}
      refute task_pid == self()
      refute_receive {:on_cancel, _, _}
    end

    test "is not called for flows active within flow_ttl" do
      {pid, name} = start_engine(flow_ttl: :timer.hours(1))

      Engine.start_flow(123, CancellingFlow, %{test_pid: self()}, name)
      send(pid, :sweep)

      assert Engine.active_flow?(123, name)
      refute_receive {:on_cancel, _, _}
    end

    test "is never swept with flow_ttl: :infinity" do
      {pid, name} = start_engine(flow_ttl: :infinity)

      Engine.start_flow(123, CancellingFlow, %{test_pid: self()}, name)
      send(pid, :sweep)

      assert Engine.active_flow?(123, name)
    end
  end

  describe "error handling" do
    @tag :capture_log
    test "crashing handle_input cancels the flow and runs on_cancel once" do
      {_pid, name} = start_engine()

      Engine.start_flow(123, CrashingFlow, %{test_pid: self()}, name)
      assert_receive {:sent, %{text: "This will crash."}}

      assert :handled = Engine.dispatch(msg_update("raise", 123), name)

      # Flow should be removed after crash
      refute Engine.active_flow?(123, name)
      assert_received {:on_cancel, 123}
      refute_received {:on_cancel, 123}
    end

    @tag :capture_log
    test "an exit or throw in handle_input is isolated to that chat's flow" do
      {pid, name} = start_engine()

      Engine.start_flow(100, TestRegistration, %{test_pid: self()}, name)
      Engine.start_flow(123, CrashingFlow, %{test_pid: self()}, name)
      Engine.start_flow(124, CrashingFlow, %{test_pid: self()}, name)

      assert :handled = Engine.dispatch(msg_update("exit", 123), name)
      assert :handled = Engine.dispatch(msg_update("throw", 124), name)

      assert Process.alive?(pid)
      assert_received {:on_cancel, 123}
      assert_received {:on_cancel, 124}
      refute Engine.active_flow?(123, name)
      refute Engine.active_flow?(124, name)
      assert Engine.active_flow?(100, name)
    end

    test "format_status/1 redacts the bot token carried in opts" do
      status = %{
        state: %{
          flows: %{},
          opts: [token: "SECRET-ENGINE-TOKEN", name: :x],
          sender: fn _, _ -> :ok end,
          answer_callback: fn _, _ -> :ok end
        }
      }

      redacted = Engine.format_status(status)
      assert redacted.state.opts[:token] == "[REDACTED]"
      refute inspect(redacted.state.opts) =~ "SECRET-ENGINE-TOKEN"
    end

    test "hides the token from :sys.get_status/1 (exercises the real OTP callback path)" do
      # The direct-call test above passes even if format_status/1 has the wrong
      # callback shape (OTP would silently skip it, leaking the token). Drive the
      # token through :sys.get_status so a broken callback fails OPEN visibly here.
      {pid, _name} = start_engine(token: "SUPER-SECRET-ENGINE-OTP-TOKEN")

      dump = inspect(:sys.get_status(pid), limit: :infinity, printable_limit: :infinity)

      refute dump =~ "SUPER-SECRET-ENGINE-OTP-TOKEN"
      assert dump =~ "[REDACTED]"
    end

    test "a broken flow_module fails to start without crashing the Engine or other chats" do
      {pid, name} = start_engine()

      # A healthy flow on another chat that must survive the broken start.
      assert :ok = Engine.start_flow(100, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 100, text: "What's your name?"}}

      # NotAFlow has no __steps__/0, so Runner.start raises. The Engine degrades
      # to an error instead of crashing and taking down every chat's flow state.
      assert {:error, :flow_start_failed} = Engine.start_flow(200, NotAFlow, %{}, name)

      # Same Engine process (never crashed); the healthy flow is untouched.
      assert Process.alive?(pid)
      assert Engine.active_flow?(100, name)
      refute Engine.active_flow?(200, name)

      # And the surviving flow still advances normally.
      assert :handled = Engine.dispatch(msg_update("Alice", 100), name)
      assert_receive {:sent, %{chat_id: 100, text: "Confirm?"}}
    end

    test "a raising sender during start does not crash the Engine or drop other chats' flows" do
      test_pid = self()

      # Sender raises for chat 666 (mimics a misconfig / bad custom sender), forwards
      # everything else. Without isolation this raise crashes the Engine mid-start.
      sender = fn
        %{chat_id: 666}, _opts ->
          raise "sender boom (start)"

        params, _opts ->
          send(test_pid, {:sent, params})
          {:ok, %{}}
      end

      {pid, name} = start_engine(sender: sender)

      # Healthy flow on chat 100 must survive the broken send on chat 666.
      assert :ok = Engine.start_flow(100, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 100, text: "What's your name?"}}

      # The first-prompt send raises, but the failure is isolated in execute_effects,
      # so the start still succeeds and the Engine never crashes.
      assert :ok = Engine.start_flow(666, TestRegistration, %{test_pid: self()}, name)

      assert Process.alive?(pid)
      assert Engine.active_flow?(666, name)
      assert Engine.active_flow?(100, name)

      # The surviving flow still advances normally.
      assert :handled = Engine.dispatch(msg_update("Alice", 100), name)
      assert_receive {:sent, %{chat_id: 100, text: "Confirm?"}}
    end

    test "a raising sender during update handling does not crash the Engine or drop other chats' flows" do
      test_pid = self()

      # Sender raises only when chat 777's flow tries to send its second prompt.
      sender = fn
        %{chat_id: 777, text: "Confirm?"}, _opts ->
          raise "sender boom (update)"

        params, _opts ->
          send(test_pid, {:sent, params})
          {:ok, %{}}
      end

      {pid, name} = start_engine(sender: sender)

      assert :ok = Engine.start_flow(100, TestRegistration, %{test_pid: self()}, name)
      assert_receive {:sent, %{chat_id: 100, text: "What's your name?"}}

      assert :ok = Engine.start_flow(777, TestRegistration, %{test_pid: self()}, name)
      # 777's first prompt sends fine ("What's your name?" != "Confirm?").
      assert_receive {:sent, %{chat_id: 777, text: "What's your name?"}}

      # Advancing 777 emits "Confirm?", whose send raises inside handle_info —
      # must be isolated so the Engine survives and other chats are unaffected.
      assert :handled = Engine.dispatch(msg_update("Alice", 777), name)

      assert Process.alive?(pid)
      assert Engine.active_flow?(100, name)
      assert Engine.active_flow?(777, name)

      # The healthy chat is completely unaffected and still advances.
      assert :handled = Engine.dispatch(msg_update("Bob", 100), name)
      assert_receive {:sent, %{chat_id: 100, text: "Confirm?"}}
    end
  end
end
