defmodule Hotline.BroadwayProducerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Hotline.BroadwayProducer

  # Starts the producer with a stub getUpdates. `respond` maps the 1-based call
  # number to a response; each call reports {:request, n, params, task_pid} to the
  # test process first.
  defp start_producer(respond, opts \\ []) do
    test_pid = self()
    counter = :atomics.new(1, [])

    request_fun = fn "getUpdates", params, _opts ->
      n = :atomics.add_get(counter, 1, 1)
      send(test_pid, {:request, n, params, self()})
      respond.(n)
    end

    opts = Keyword.merge([token: "test-token", request_fun: request_fun], opts)
    start_supervised!({BroadwayProducer, opts})
  end

  # Consumes `count` events from `producer` in a separate process; the returned
  # task resolves to the update ids.
  defp consume(producer, max_demand, count) do
    Task.async(fn ->
      [{producer, max_demand: max_demand}]
      |> GenStage.stream()
      |> Enum.take(count)
      |> Enum.map(& &1.data.update_id)
    end)
  end

  defp updates(ids), do: {:ok, Enum.map(ids, &%{"update_id" => &1})}

  test "serves leftover demand after a partial batch and advances the offset" do
    producer =
      start_producer(fn
        1 -> updates([10])
        2 -> updates([11, 12])
        _ -> {:ok, []}
      end)

    task = consume(producer, 10, 3)

    assert Task.await(task, 2_000) == [10, 11, 12]
    assert_received {:request, 1, %{offset: 0, limit: 10, timeout: 30}, _}
    assert_received {:request, 2, %{offset: 11, limit: 9}, _}
    assert_receive {:request, 3, %{offset: 13, limit: 7}, _}
  end

  test "caps the getUpdates limit at 100" do
    producer = start_producer(fn _ -> {:ok, []} end)

    consume(producer, 500, 1)

    assert_receive {:request, 1, %{limit: 100}, _}
  end

  test "keeps at most one getUpdates in flight and stays responsive meanwhile" do
    producer =
      start_producer(fn
        1 ->
          receive do
            :go -> updates([5])
          end

        _ ->
          {:ok, []}
      end)

    first = consume(producer, 10, 1)
    assert_receive {:request, 1, _, fetch_pid}

    # More demand while the fetch is open: no second request, and the producer
    # still answers system messages.
    consume(producer, 10, 1)
    refute_receive {:request, 2, _, _}, 100
    assert {:status, _, _, _} = :sys.get_status(producer)

    send(fetch_pid, :go)
    assert Task.await(first, 2_000) == [5]
  end

  test "retries after a crashed fetch" do
    producer =
      start_producer(fn
        1 -> raise "boom"
        _ -> updates([7])
      end)

    capture_log(fn ->
      assert Task.await(consume(producer, 10, 1), 3_000) == [7]
    end)

    assert_received {:request, 2, %{offset: 0}, _}
  end

  test "ignores stray messages" do
    producer = start_producer(fn _ -> {:ok, []} end)

    send(producer, :stray)
    send(producer, {make_ref(), :late_reply})
    send(producer, {:DOWN, make_ref(), :process, self(), :normal})

    assert {:status, ^producer, _, _} = :sys.get_status(producer)
    assert Process.alive?(producer)
  end

  test "keeps the token out of :sys.get_status/1" do
    producer = start_producer(fn _ -> {:ok, []} end, token: "SUPER-SECRET-BROADWAY-TOKEN")

    consume(producer, 10, 1)
    assert_receive {:request, 1, _, _}

    dump = inspect(:sys.get_status(producer), limit: :infinity, printable_limit: :infinity)
    refute dump =~ "SUPER-SECRET-BROADWAY-TOKEN"
  end
end
