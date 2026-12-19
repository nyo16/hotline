defmodule Hotline.StreamTest do
  use ExUnit.Case, async: true

  alias Hotline.Error
  alias Hotline.Types.Update

  test "emits parsed updates and advances the offset" do
    test_pid = self()

    request_fun = fn "getUpdates", params, opts ->
      send(test_pid, {:get_updates, params, opts})

      case params.offset do
        0 -> {:ok, [%{"update_id" => 10}, %{"update_id" => 11}]}
        12 -> {:ok, [%{"update_id" => 12}]}
      end
    end

    updates =
      Hotline.Stream.resource(request_fun: request_fun, token: "t", timeout: 5)
      |> Enum.take(3)

    assert [%Update{update_id: 10}, %Update{update_id: 11}, %Update{update_id: 12}] = updates
    assert_received {:get_updates, %{offset: 0, timeout: 5}, [token: "t"]}
    assert_received {:get_updates, %{offset: 12, timeout: 5}, _}
  end

  test "empty batches keep the offset" do
    {:ok, agent} = Agent.start_link(fn -> [{:ok, []}, {:ok, [%{"update_id" => 1}]}] end)
    test_pid = self()

    request_fun = fn "getUpdates", params, _opts ->
      send(test_pid, {:offset, params.offset})
      Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
    end

    assert [%Update{update_id: 1}] =
             Hotline.Stream.resource(request_fun: request_fun) |> Enum.take(1)

    assert_received {:offset, 0}
    assert_received {:offset, 0}
  end

  for code <- [401, 404] do
    test "API error #{code} raises" do
      request_fun = fn _, _, _ -> {:error, Error.api(unquote(code), "Unauthorized")} end

      assert_raise RuntimeError, ~r/check the bot token/, fn ->
        Hotline.Stream.resource(request_fun: request_fun) |> Enum.take(1)
      end
    end
  end
end
