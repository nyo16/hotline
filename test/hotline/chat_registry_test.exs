defmodule Hotline.ChatRegistryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Hotline.ChatRegistry

  # A Store.ETS-backed test adapter that reports close/1 to the test process and can
  # be told to fail every put/4.
  defmodule ProbeStore do
    @behaviour Hotline.Store

    alias Hotline.Store.ETS

    @impl true
    def init(opts) do
      {:ok, table} = ETS.init([])
      {:ok, %{table: table, test_pid: opts[:test_pid], fail_put: opts[:fail_put]}}
    end

    @impl true
    def put(%{fail_put: true}, _coll, _key, _value), do: {:error, :disk_full}
    def put(h, coll, key, value), do: ETS.put(h.table, coll, key, value)

    @impl true
    def delete(h, coll, key), do: ETS.delete(h.table, coll, key)

    @impl true
    def get(h, coll, key), do: ETS.get(h.table, coll, key)

    @impl true
    def list(h, coll), do: ETS.list(h.table, coll)

    @impl true
    def keys(h, coll), do: ETS.keys(h.table, coll)

    @impl true
    def close(h) do
      send(h.test_pid, {:store_closed, self()})
      ETS.close(h.table)
    end
  end

  defp uniq_name(prefix), do: :"#{prefix}#{System.unique_integer([:positive])}"

  # Start the registry under the test supervisor (the real shutdown path: an exit
  # signal, not GenServer.stop/1). The child id is the registry name so a test can
  # stop it and start it again under the same name.
  defp start_registry(opts, child_opts \\ []) do
    start_supervised!({ChatRegistry, opts}, [id: opts[:name]] ++ child_opts)
  end

  defp chat_entry(id, last_seen, fields \\ []) do
    Map.merge(
      %{
        id: id,
        type: "private",
        title: nil,
        first_name: "Old",
        last_name: nil,
        username: nil,
        last_seen: last_seen
      },
      Map.new(fields)
    )
  end

  # Read rows straight from a closed DETS file (the registry must be stopped).
  defp dets_rows(path) do
    table = uniq_name(:inspect_dets)
    {:ok, ^table} = :dets.open_file(table, file: String.to_charlist(path))

    try do
      :dets.match_object(table, :_)
    after
      :dets.close(table)
    end
  end

  defp seed_dets(path, rows) do
    table = uniq_name(:seed_dets)
    {:ok, ^table} = :dets.open_file(table, file: String.to_charlist(path))
    :ok = :dets.insert(table, rows)
    :ok = :dets.close(table)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  @tag :tmp_dir
  test "tracks chats from updates and persists via the store", %{tmp_dir: tmp_dir} do
    name = uniq_name(:TestRegistry)
    pid = start_registry(name: name, dets_path: Path.join(tmp_dir, "test_chats.dets"))

    ChatRegistry.track(%Hotline.Types.Chat{id: 123, type: "private", first_name: "Alice"}, name)
    # FIFO barrier: the cast has been applied once this returns.
    :sys.get_state(pid)

    assert ChatRegistry.count(name) == 1
    assert %{id: 123, first_name: "Alice", type: "private"} = ChatRegistry.get(123, name)
    assert [%{id: 123}] = ChatRegistry.list(name)
  end

  @tag :tmp_dir
  test "a supervised stop closes the store and erases the read descriptor",
       %{tmp_dir: tmp_dir} do
    dets_path = Path.join(tmp_dir, "persist_chats.dets")
    name = uniq_name(:PersistRegistry)
    opts = [name: name, dets_path: dets_path, sync_interval: :infinity]
    pid = start_registry(opts)

    ChatRegistry.track(%Hotline.Types.Chat{id: 456, type: "group", title: "Test Group"}, name)
    :sys.get_state(pid)

    :ok = stop_supervised(name)
    assert :persistent_term.get({ChatRegistry, name}, :absent) == :absent

    # terminate/2 closed the file, so it can be opened under a different table name.
    assert [{{:chats, 456}, %{title: "Test Group"}}] = dets_rows(dets_path)

    # Restart on the same path: a fresh cache warmed from the store.
    start_registry(opts)
    assert ChatRegistry.count(name) == 1
    assert %{id: 456, title: "Test Group"} = ChatRegistry.get(456, name)
  end

  test "a supervised stop calls Store.close/1" do
    name = uniq_name(:CloseRegistry)
    pid = start_registry(name: name, store: {ProbeStore, test_pid: self()})

    assert %{store_mod: ProbeStore} = :persistent_term.get({ChatRegistry, name})

    :ok = stop_supervised(name)
    assert_received {:store_closed, ^pid}
    assert :persistent_term.get({ChatRegistry, name}, :absent) == :absent
  end

  @tag :tmp_dir
  test "a write survives a brutal kill of the registry process", %{tmp_dir: tmp_dir} do
    dets_path = Path.join(tmp_dir, "crash_chats.dets")
    name = uniq_name(:CrashRegistry)
    # No periodic flush, and no explicit sync: when the owning process dies, even
    # with :kill (terminate/2 never runs), the DETS server closes the table and
    # flushes it. Only the whole VM dying can lose unflushed writes.
    opts = [name: name, dets_path: dets_path, sync_interval: :infinity]
    pid = start_registry(opts, restart: :temporary)

    ChatRegistry.track(%Hotline.Types.Chat{id: 999, type: "private", first_name: "Crash"}, name)
    :sys.get_state(pid)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    # Reopen under the SAME name, as a supervisor restart does. The DETS table name
    # is derived from the registry name, so open_file attaches to the same table
    # even if the DETS server has not finished closing the dead owner's handle.
    start_registry(opts)

    assert ChatRegistry.count(name) == 1
    assert %{id: 999, first_name: "Crash"} = ChatRegistry.get(999, name)
  end

  @tag :tmp_dir
  test "migrates 0.2.x {chat_id, entry} rows on open", %{tmp_dir: tmp_dir} do
    dets_path = Path.join(tmp_dir, "legacy_chats.dets")
    legacy = chat_entry(42, 1_700_000_000, first_name: "Legacy")
    seed_dets(dets_path, [{42, legacy}])

    name = uniq_name(:LegacyRegistry)

    log =
      capture_log([level: :info], fn ->
        start_registry(name: name, dets_path: dets_path)
      end)

    assert log =~ "migrated 1 legacy row"
    assert ChatRegistry.get(42, name) == legacy
    assert ChatRegistry.list(name) == [legacy]
    assert ChatRegistry.count(name) == 1

    # The file holds only the new layout afterwards.
    :ok = stop_supervised(name)
    assert dets_rows(dets_path) == [{{:chats, 42}, legacy}]
  end

  @tag :tmp_dir
  test "creates missing directories 0700 and the file 0600", %{tmp_dir: tmp_dir} do
    outer = Path.join(tmp_dir, "private")
    inner = Path.join(outer, "nested")
    dets_path = Path.join(inner, "chats.dets")

    start_registry(name: uniq_name(:PermRegistry), dets_path: dets_path)

    assert mode(outer) == 0o700
    assert mode(inner) == 0o700
    assert mode(dets_path) == 0o600
  end

  @tag :tmp_dir
  test "leaves a pre-existing directory's mode alone", %{tmp_dir: tmp_dir} do
    File.chmod!(tmp_dir, 0o755)
    dets_path = Path.join(tmp_dir, "chats.dets")

    start_registry(name: uniq_name(:SharedDirRegistry), dets_path: dets_path)

    assert mode(tmp_dir) == 0o755
    assert mode(dets_path) == 0o600
  end

  @tag :tmp_dir
  test "fails init with an error tuple when the directory cannot be created",
       %{tmp_dir: tmp_dir} do
    blocker = Path.join(tmp_dir, "a_file")
    File.write!(blocker, "")
    name = uniq_name(:BadDirRegistry)

    assert {:error, {{:store_init_failed, _reason}, _child}} =
             start_supervised(
               {ChatRegistry, name: name, dets_path: Path.join(blocker, "x/c.dets")},
               id: name
             )
  end

  @tag :tmp_dir
  test "tracks a raw string-keyed chat map", %{tmp_dir: tmp_dir} do
    name = uniq_name(:RawRegistry)
    pid = start_registry(name: name, dets_path: Path.join(tmp_dir, "raw_chats.dets"))

    ChatRegistry.track(%{"id" => 321, "type" => "private", "first_name" => "Raw"}, name)
    :sys.get_state(pid)

    assert %{id: 321, first_name: "Raw", type: "private"} = ChatRegistry.get(321, name)
  end

  @tag :tmp_dir
  test "auto-tracks chats from update messages", %{tmp_dir: tmp_dir} do
    name = uniq_name(:PubSubRegistry)
    pid = start_registry(name: name, dets_path: Path.join(tmp_dir, "pubsub_chats.dets"))

    update = %Hotline.Types.Update{
      update_id: 1,
      message: %Hotline.Types.Message{
        message_id: 1,
        date: 0,
        chat: %Hotline.Types.Chat{id: 789, type: "private", first_name: "Bob"},
        text: "hello"
      }
    }

    send(pid, {:hotline_update, update})
    :sys.get_state(pid)

    assert %{id: 789, first_name: "Bob"} = ChatRegistry.get(789, name)
  end

  test "supports an explicit :store backend (in-memory ETS, no files)" do
    name = uniq_name(:EtsStoreRegistry)
    pid = start_registry(name: name, store: {Hotline.Store.ETS, name: :"#{name}.EtsStore"})

    ChatRegistry.track(%Hotline.Types.Chat{id: 42, type: "private", first_name: "Eph"}, name)
    :sys.get_state(pid)

    assert %{id: 42, first_name: "Eph"} = ChatRegistry.get(42, name)
    assert ChatRegistry.count(name) == 1
  end

  test "the read cache is protected: only the registry can write it" do
    name = uniq_name(:ProtectedRegistry)
    start_registry(name: name, store: {ProbeStore, test_pid: self()})

    assert :ets.info(:"#{name}.Cache", :protection) == :protected
    assert_raise ArgumentError, fn -> :ets.insert(:"#{name}.Cache", {1, %{id: 1}, 0}) end
  end

  test "a failed store write is logged and leaves the cache untouched" do
    name = uniq_name(:FailingRegistry)
    pid = start_registry(name: name, store: {ProbeStore, test_pid: self(), fail_put: true})

    log =
      capture_log(fn ->
        ChatRegistry.track(%Hotline.Types.Chat{id: 7, type: "private"}, name)
        :sys.get_state(pid)
      end)

    assert log =~ "could not persist chat 7"
    assert log =~ ":disk_full"
    assert ChatRegistry.get(7, name) == nil
    assert ChatRegistry.count(name) == 0
  end

  @tag :tmp_dir
  test "a last_seen-only change within 60 s updates the cache but not the store",
       %{tmp_dir: tmp_dir} do
    dets_path = Path.join(tmp_dir, "fresh_chats.dets")
    stored_seen = System.system_time(:second) - 10
    seed_dets(dets_path, [{{:chats, 1}, chat_entry(1, stored_seen)}])

    name = uniq_name(:FreshRegistry)
    pid = start_registry(name: name, dets_path: dets_path)

    ChatRegistry.track(%Hotline.Types.Chat{id: 1, type: "private", first_name: "Old"}, name)
    :sys.get_state(pid)

    # The cache is exact...
    assert ChatRegistry.get(1, name).last_seen > stored_seen

    # ...while the durable copy kept its last_seen.
    :ok = stop_supervised(name)
    assert [{{:chats, 1}, %{last_seen: ^stored_seen}}] = dets_rows(dets_path)
  end

  @tag :tmp_dir
  test "a stale last_seen or a changed field is written to the store",
       %{tmp_dir: tmp_dir} do
    dets_path = Path.join(tmp_dir, "stale_chats.dets")
    now = System.system_time(:second)

    seed_dets(dets_path, [
      {{:chats, 1}, chat_entry(1, now - 120)},
      {{:chats, 2}, chat_entry(2, now - 10)}
    ])

    name = uniq_name(:StaleRegistry)
    pid = start_registry(name: name, dets_path: dets_path, cache: false)

    ChatRegistry.track(%Hotline.Types.Chat{id: 1, type: "private", first_name: "Old"}, name)
    ChatRegistry.track(%Hotline.Types.Chat{id: 2, type: "private", first_name: "Renamed"}, name)
    :sys.get_state(pid)

    assert ChatRegistry.get(1, name).last_seen >= now
    assert %{first_name: "Renamed", last_seen: seen} = ChatRegistry.get(2, name)
    assert seen >= now
  end

  @tag :tmp_dir
  test "with cache: false, reads go through to the store (no in-RAM cache)", %{tmp_dir: tmp_dir} do
    name = uniq_name(:NoCacheRegistry)

    pid =
      start_registry(
        name: name,
        dets_path: Path.join(tmp_dir, "nocache_chats.dets"),
        cache: false
      )

    # No front cache table is created when caching is disabled.
    assert :ets.whereis(:"#{name}.Cache") == :undefined

    ChatRegistry.track(%Hotline.Types.Chat{id: 5, type: "private", first_name: "Through"}, name)
    :sys.get_state(pid)

    # Reads are served straight from the durable store (no GenServer round-trip).
    assert %{id: 5, first_name: "Through"} = ChatRegistry.get(5, name)
    assert ChatRegistry.count(name) == 1
    assert [%{id: 5}] = ChatRegistry.list(name)
    assert ChatRegistry.get(404, name) == nil
  end
end
