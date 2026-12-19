defmodule HotlineTest do
  use ExUnit.Case, async: true

  alias Hotline.Types.{Message, User}

  defp opts do
    [
      token: "123:TEST",
      base_url: "http://telegram.test",
      req_options: [plug: {Req.Test, __MODULE__}, retry: false]
    ]
  end

  defp stub_result(result) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:request, conn.request_path, body})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(%{ok: true, result: result}))
    end)
  end

  test "get_me/1 returns a parsed %User{}" do
    stub_result(%{id: 1, is_bot: true, first_name: "Bot", username: "test_bot"})

    assert {:ok, %User{id: 1, is_bot: true, username: "test_bot"}} = Hotline.get_me(opts())
    assert_received {:request, "/bot123:TEST/getMe", _}
  end

  describe "edit_message_text/2" do
    test "returns a parsed %Message{} for chat messages" do
      stub_result(%{message_id: 7, date: 0, chat: %{id: 1, type: "private"}, text: "new"})

      assert {:ok, %Message{message_id: 7, text: "new"}} =
               Hotline.edit_message_text(%{chat_id: 1, message_id: 7, text: "new"}, opts())
    end

    test "returns {:ok, true} for inline messages" do
      stub_result(true)

      assert {:ok, true} =
               Hotline.edit_message_text(%{inline_message_id: "abc", text: "new"}, opts())
    end
  end

  describe "delete_webhook" do
    test "delete_webhook/2 sends params" do
      stub_result(true)

      assert {:ok, true} = Hotline.delete_webhook(%{drop_pending_updates: true}, opts())
      assert_received {:request, "/bot123:TEST/deleteWebhook", body}
      assert JSON.decode!(body) == %{"drop_pending_updates" => true}
    end

    test "delete_webhook/1 sends empty params" do
      stub_result(true)

      assert {:ok, true} = Hotline.delete_webhook(opts())
      assert_received {:request, "/bot123:TEST/deleteWebhook", "{}"}
    end
  end
end
