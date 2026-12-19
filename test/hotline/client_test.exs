defmodule Hotline.ClientTest do
  use ExUnit.Case, async: true

  alias Hotline.{Client, Error}

  @token "123:SECRET"

  # Req adapters run in the caller (test) process.
  defmodule UrlLeakingAdapter do
    def run(request) do
      {request, RuntimeError.exception("failed to reach #{URI.to_string(request.url)}")}
    end
  end

  defmodule CaptureOptionsAdapter do
    def run(request) do
      send(self(), {:receive_timeout, request.options[:receive_timeout]})
      {request, Req.Response.new(status: 200, body: JSON.encode!(%{ok: true, result: []}))}
    end
  end

  # `adapter:` in `extra` replaces the Req.Test plug (a plug overrides adapters).
  defp opts(extra \\ []) do
    transport = if extra[:adapter], do: [], else: [plug: {Req.Test, __MODULE__}]

    [
      token: @token,
      base_url: "http://telegram.test",
      req_options: transport ++ [retry_delay: fn _ -> 0 end, retry_log_level: false] ++ extra
    ]
  end

  def handle_telemetry(event, _measurements, metadata, test_pid) do
    if self() == test_pid, do: send(test_pid, {:telemetry, event, metadata})
  end

  defp send_json(conn, data, status \\ 200) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, JSON.encode!(data))
  end

  defp ok(conn, result), do: send_json(conn, %{ok: true, result: result})

  defp counting_stub(fun) do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, :hit)
      fun.(conn)
    end)
  end

  defp hits(count \\ 0) do
    receive do
      :hit -> hits(count + 1)
    after
      0 -> count
    end
  end

  describe "JSON encoding" do
    test "posts JSON to /bot<token>/<method> and drops nil params" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request, conn.method, conn.request_path, conn.req_headers, body})
        ok(conn, %{"message_id" => 1})
      end)

      assert {:ok, %{"message_id" => 1}} =
               Client.request(
                 "sendMessage",
                 %{chat_id: 1, text: "hi", reply_markup: %{inline_keyboard: []}, parse_mode: nil},
                 opts()
               )

      assert_received {:request, "POST", "/bot123:SECRET/sendMessage", headers, body}
      assert {"content-type", "application/json"} in headers

      assert JSON.decode!(body) == %{
               "chat_id" => 1,
               "text" => "hi",
               "reply_markup" => %{"inline_keyboard" => []}
             }
    end
  end

  describe "multipart encoding" do
    setup do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:multipart, Plug.Conn.get_req_header(conn, "content-type"), body})
        ok(conn, %{"message_id" => 2})
      end)

      :ok
    end

    @tag :tmp_dir
    test "{:file, path} sends the file with filename and content type", %{tmp_dir: dir} do
      path = Path.join(dir, "hello.txt")
      File.write!(path, "file body")

      assert {:ok, %{"message_id" => 2}} =
               Client.request(
                 "sendDocument",
                 %{chat_id: 42, document: {:file, path}, caption: nil},
                 opts()
               )

      assert_received {:multipart, ["multipart/form-data" <> _], body}
      assert body =~ ~s(name="document"; filename="hello.txt")
      assert body =~ ~r/content-type: text\/plain/i
      assert body =~ "file body"
      assert body =~ ~s(name="chat_id"\r\n\r\n42)
      refute body =~ ~s(name="caption")
    end

    test "{:file_content, data, name} sends the binary with filename and content type" do
      assert {:ok, _} =
               Client.request(
                 "sendPhoto",
                 %{chat_id: 42, photo: {:file_content, <<1, 2, 3>>, "pic.png"}},
                 opts()
               )

      assert_received {:multipart, ["multipart/form-data" <> _], body}
      assert body =~ ~s(name="photo"; filename="pic.png")
      assert body =~ ~r/content-type: image\/png/i
      assert body =~ <<1, 2, 3>>
    end
  end

  describe "response mapping" do
    test "ok=false becomes an :api error with parameters" do
      Req.Test.stub(__MODULE__, fn conn ->
        send_json(
          conn,
          %{
            ok: false,
            error_code: 429,
            description: "Too Many Requests",
            parameters: %{retry_after: 5}
          },
          429
        )
      end)

      assert {:error, %Error{type: :api, code: 429, message: "Too Many Requests"} = error} =
               Client.request("sendMessage", %{chat_id: 1, text: "x"}, opts())

      assert Error.retry_after(error) == 5
    end

    test "a non-JSON body becomes a :transport error" do
      Req.Test.stub(__MODULE__, fn conn ->
        Plug.Conn.send_resp(conn, 502, "<html>Bad Gateway</html>")
      end)

      assert {:error, %Error{type: :transport, code: nil}} = Client.request("getMe", %{}, opts())
    end
  end

  describe "retry policy" do
    test "econnrefused is retried up to 3 times" do
      counting_stub(&Req.Test.transport_error(&1, :econnrefused))

      assert {:error, %Error{type: :transport, message: message}} =
               Client.request("getMe", %{}, opts())

      assert message =~ "econnrefused"
      assert hits() == 4
    end

    test "econnrefused followed by success returns the result" do
      test_pid = self()
      {:ok, agent} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(__MODULE__, fn conn ->
        send(test_pid, :hit)

        case Agent.get_and_update(agent, &{&1, &1 + 1}) do
          0 -> Req.Test.transport_error(conn, :econnrefused)
          _ -> ok(conn, true)
        end
      end)

      assert {:ok, true} = Client.request("getMe", %{}, opts())
      assert hits() == 2
    end

    test "timeout is not retried" do
      counting_stub(&Req.Test.transport_error(&1, :timeout))

      assert {:error, %Error{type: :transport}} =
               Client.request("sendMessage", %{chat_id: 1, text: "x"}, opts())

      assert hits() == 1
    end

    test "HTTP 500 is not retried" do
      counting_stub(
        &send_json(&1, %{ok: false, error_code: 500, description: "Internal Server Error"}, 500)
      )

      assert {:error, %Error{type: :api, code: 500}} =
               Client.request("sendMessage", %{chat_id: 1, text: "x"}, opts())

      assert hits() == 1
    end

    test "redirects are not followed" do
      counting_stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://elsewhere.test/")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert {:error, %Error{type: :transport}} = Client.request("getMe", %{}, opts())
      assert hits() == 1
    end
  end

  test "token is redacted from error messages" do
    assert {:error, %Error{message: message}} =
             Client.request("getMe", %{}, opts(adapter: UrlLeakingAdapter))

    assert message =~ "/bot[REDACTED]/getMe"
    refute message =~ "SECRET"
  end

  test "token whitespace is trimmed before building the URL" do
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test_pid, {:path, conn.request_path})
      ok(conn, true)
    end)

    assert {:ok, true} = Client.request("getMe", %{}, Keyword.put(opts(), :token, " #{@token}\n"))
    assert_received {:path, "/bot123:SECRET/getMe"}
  end

  describe "receive_timeout" do
    test "getUpdates derives it from the atom timeout param" do
      assert {:ok, []} =
               Client.request(
                 "getUpdates",
                 %{timeout: 30},
                 opts(adapter: CaptureOptionsAdapter)
               )

      assert_received {:receive_timeout, 40_000}
    end

    test "getUpdates derives it from a string-keyed timeout param" do
      assert {:ok, []} =
               Client.request(
                 "getUpdates",
                 %{"timeout" => "5"},
                 opts(adapter: CaptureOptionsAdapter)
               )

      assert_received {:receive_timeout, 15_000}
    end

    test "getUpdates without timeout uses the grace period" do
      assert {:ok, []} =
               Client.request("getUpdates", %{}, opts(adapter: CaptureOptionsAdapter))

      assert_received {:receive_timeout, 10_000}
    end

    test "other methods keep Req's default" do
      assert {:ok, []} = Client.request("getMe", %{}, opts(adapter: CaptureOptionsAdapter))
      assert_received {:receive_timeout, nil}
    end
  end

  describe "telemetry" do
    setup do
      test_pid = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach_many(
        id,
        [[:hotline, :request, :start], [:hotline, :request, :stop]],
        &__MODULE__.handle_telemetry/4,
        test_pid
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "stop metadata carries result and error; file payloads are replaced by filenames" do
      Req.Test.stub(__MODULE__, fn conn ->
        send_json(conn, %{ok: false, error_code: 400, description: "Bad Request"}, 400)
      end)

      assert {:error, %Error{code: 400} = error} =
               Client.request(
                 "sendPhoto",
                 %{chat_id: 1, photo: {:file_content, "BINARY", "pic.png"}},
                 opts()
               )

      assert_received {:telemetry, [:hotline, :request, :start], %{params: start_params}}
      assert start_params.photo == {:file_content, "pic.png"}

      assert_received {:telemetry, [:hotline, :request, :stop],
                       %{method: "sendPhoto", result: :error, error: ^error, params: params}}

      assert params == %{chat_id: 1, photo: {:file_content, "pic.png"}}
    end

    @tag :tmp_dir
    test "{:file, path} is reported by basename and success has no error", %{tmp_dir: dir} do
      path = Path.join(dir, "doc.txt")
      File.write!(path, "x")
      Req.Test.stub(__MODULE__, &ok(&1, %{"message_id" => 1}))

      assert {:ok, _} =
               Client.request("sendDocument", %{chat_id: 1, document: {:file, path}}, opts())

      assert_received {:telemetry, [:hotline, :request, :stop],
                       %{result: :ok, error: nil, params: %{document: {:file, "doc.txt"}}}}
    end
  end
end
