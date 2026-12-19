defmodule Hotline.WebhookTest do
  # Uses the global "hotline:updates" topic and app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Hotline.Webhook
  alias Hotline.Webhook.Router

  @secret "my-secret"

  setup do
    previous = Application.fetch_env(:hotline, :webhook_secret)
    Application.put_env(:hotline, :webhook_secret, @secret)
    Phoenix.PubSub.subscribe(Hotline.PubSub, "hotline:updates")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:hotline, :webhook_secret, value)
        :error -> Application.delete_env(:hotline, :webhook_secret)
      end
    end)
  end

  defp update_body(update_id) do
    JSON.encode!(%{
      "update_id" => update_id,
      "message" => %{
        "message_id" => 1,
        "chat" => %{"id" => 456, "type" => "private"},
        "text" => "hello",
        "date" => 1_234_567_890
      }
    })
  end

  defp post(body, headers \\ [{"x-telegram-bot-api-secret-token", @secret}]) do
    conn =
      Plug.Test.conn(:post, "/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")

    %{conn | req_headers: conn.req_headers ++ headers}
    |> Webhook.call(Webhook.init([]))
  end

  test "correct secret returns 200 and broadcasts the update" do
    conn = post(update_body(456))

    assert conn.status == 200
    assert_receive {:hotline_update, %Hotline.Types.Update{update_id: 456}}
  end

  test "wrong secret returns 401 without broadcasting" do
    conn = post(update_body(1), [{"x-telegram-bot-api-secret-token", "wrong-secret"}])

    assert conn.status == 401
    refute_received {:hotline_update, _}
  end

  test "missing secret header returns 401" do
    conn = post(update_body(1), [])

    assert conn.status == 401
    refute_received {:hotline_update, _}
  end

  test "duplicated secret header returns 401" do
    conn =
      post(update_body(1), [
        {"x-telegram-bot-api-secret-token", @secret},
        {"x-telegram-bot-api-secret-token", @secret}
      ])

    assert conn.status == 401
  end

  test "unset secret fails closed with 401 and logs an error once" do
    Application.delete_env(:hotline, :webhook_secret)
    :persistent_term.erase({Webhook, :unset_secret_logged})

    log =
      capture_log(fn ->
        assert post(update_body(1), []).status == 401
        assert post(update_body(2), []).status == 401
      end)

    assert log =~ ":webhook_secret is not configured"
    assert log =~ ":disabled"
    assert length(String.split(log, ":webhook_secret is not configured")) == 2
    refute_received {:hotline_update, _}
  end

  test "empty secret (e.g. a blank env var) is treated as unset" do
    Application.put_env(:hotline, :webhook_secret, "")

    capture_log(fn ->
      assert post(update_body(1), [{"x-telegram-bot-api-secret-token", ""}]).status == 401
    end)

    refute_received {:hotline_update, _}
  end

  test ":disabled accepts unauthenticated requests" do
    Application.put_env(:hotline, :webhook_secret, :disabled)

    conn = post(update_body(789), [])

    assert conn.status == 200
    assert_receive {:hotline_update, %Hotline.Types.Update{update_id: 789}}
  end

  test "malformed JSON returns 400" do
    assert post(~s({"update_id": 1,)).status == 400
    refute_received {:hotline_update, _}
  end

  test "body with a shape Update.parse/1 cannot handle returns 400" do
    assert post(~s({"update_id":1,"message":5})).status == 400
    refute_received {:hotline_update, _}
  end

  test "body without an integer update_id returns 400" do
    assert post(~s([1, 2])).status == 400
    refute_received {:hotline_update, _}
  end

  test "oversized body returns 413" do
    body = JSON.encode!(%{"update_id" => 1, "pad" => String.duplicate("a", 1_000_001)})

    assert post(body).status == 413
    refute_received {:hotline_update, _}
  end

  test "non-matching route returns 404 for authenticated requests" do
    conn =
      Plug.Test.conn(:get, "/nonexistent")
      |> Plug.Conn.put_req_header("x-telegram-bot-api-secret-token", @secret)
      |> Webhook.call(Webhook.init([]))

    assert conn.status == 404
  end

  describe "Hotline.Webhook.Router" do
    test "forwards /webhook to Hotline.Webhook" do
      conn =
        Plug.Test.conn(:post, "/webhook", update_body(321))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("x-telegram-bot-api-secret-token", @secret)
        |> Router.call(Router.init([]))

      assert conn.status == 200
      assert_receive {:hotline_update, %Hotline.Types.Update{update_id: 321}}
    end

    test "returns 404 outside /webhook" do
      conn =
        Plug.Test.conn(:post, "/other", "{}")
        |> Router.call(Router.init([]))

      assert conn.status == 404
    end
  end
end
