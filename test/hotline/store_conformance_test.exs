defmodule Hotline.StoreConformanceTest do
  @moduledoc """
  One contract, every adapter. Each `Hotline.Store` implementation gets its own
  `describe` block (so a failure names the adapter) and is driven through the same
  put/get/delete/list/keys assertions; the persistent ones additionally through
  close/reopen restore cycles.

  RocksDB cases are tagged `:rocksdb` and reported as skipped when the optional
  `:rocksdb` library is not loaded.
  """
  use ExUnit.Case, async: true

  alias Hotline.Store

  @rocksdb_loaded Code.ensure_loaded?(:rocksdb)

  # {module, persistent?}
  @adapters [{Store.ETS, false}, {Store.DETS, true}, {Store.RocksDB, true}]

  defp uniq(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"

  defp init_opts(Store.ETS, _tmp_dir), do: [name: uniq(:ets_store)]

  defp init_opts(Store.DETS, tmp_dir) do
    [
      name: uniq(:dets_store),
      path: Path.join(tmp_dir, "#{uniq(:f)}.dets"),
      sync_interval: :infinity
    ]
  end

  defp init_opts(Store.RocksDB, tmp_dir),
    do: [path: Path.join(tmp_dir, "#{uniq(:r)}.rocksdb")]

  for {mod, persistent?} <- @adapters do
    describe inspect(mod) do
      @describetag :tmp_dir
      @describetag adapter: mod

      if mod == Store.RocksDB do
        @describetag :rocksdb
        unless @rocksdb_loaded, do: @describetag(skip: "the :rocksdb library is not loaded")
      end

      setup %{adapter: mod, tmp_dir: tmp_dir} do
        opts = init_opts(mod, tmp_dir)
        {:ok, h} = mod.init(opts)
        %{mod: mod, opts: opts, h: h}
      end

      test "put/get/delete/list/keys", %{mod: mod, h: h} do
        try do
          assert mod.get(h, :chats, 1) == :error

          assert mod.put(h, :chats, 1, %{id: 1, name: "a"}) == :ok
          assert mod.put(h, :chats, 2, %{id: 2, name: "b"}) == :ok
          assert {:ok, %{id: 1, name: "a"}} = mod.get(h, :chats, 1)

          # Update in place
          assert mod.put(h, :chats, 1, %{id: 1, name: "a2"}) == :ok
          assert {:ok, %{id: 1, name: "a2"}} = mod.get(h, :chats, 1)

          assert Enum.sort(mod.keys(h, :chats)) == [1, 2]

          assert Enum.sort_by(mod.list(h, :chats), & &1.id) == [
                   %{id: 1, name: "a2"},
                   %{id: 2, name: "b"}
                 ]

          assert mod.delete(h, :chats, 1) == :ok
          assert mod.get(h, :chats, 1) == :error
          assert mod.keys(h, :chats) == [2]

          # Deleting a missing key is a no-op
          assert mod.delete(h, :chats, 999) == :ok
        after
          mod.close(h)
        end
      end

      test "collections are isolated in get/keys/list", %{mod: mod, h: h} do
        try do
          assert mod.put(h, :chats, 1, %{id: 1}) == :ok
          assert mod.put(h, :flows, 1, %{id: 1, flow: true}) == :ok

          assert {:ok, %{id: 1}} = mod.get(h, :chats, 1)
          assert {:ok, %{flow: true}} = mod.get(h, :flows, 1)
          assert mod.keys(h, :chats) == [1]
          assert mod.keys(h, :flows) == [1]
          assert mod.list(h, :chats) == [%{id: 1}]
          assert mod.list(h, :flows) == [%{id: 1, flow: true}]
          assert mod.list(h, :other) == []
        after
          mod.close(h)
        end
      end

      test "string and tuple keys round-trip", %{mod: mod, h: h} do
        try do
          assert mod.put(h, :flows, "chat-1", %{v: :string}) == :ok
          assert mod.put(h, :flows, {42, :step}, %{v: :tuple}) == :ok
          assert mod.put(h, :flows, {42, %{a: 1, b: 2}}, %{v: :map_key}) == :ok

          assert {:ok, %{v: :string}} = mod.get(h, :flows, "chat-1")
          assert {:ok, %{v: :tuple}} = mod.get(h, :flows, {42, :step})
          assert {:ok, %{v: :map_key}} = mod.get(h, :flows, {42, %{b: 2, a: 1}})
          assert mod.get(h, :flows, {43, :step}) == :error

          assert Enum.sort(mod.keys(h, :flows)) ==
                   Enum.sort(["chat-1", {42, :step}, {42, %{a: 1, b: 2}}])

          assert mod.delete(h, :flows, {42, :step}) == :ok
          assert mod.get(h, :flows, {42, :step}) == :error
        after
          mod.close(h)
        end
      end

      if persistent? do
        test "puts, overwrites and deletes persist across close and reopen",
             %{mod: mod, opts: opts, h: h} do
          assert mod.put(h, :chats, 7, %{id: 7, name: "lucky"}) == :ok
          assert mod.put(h, :chats, 8, %{id: 8, name: "old"}) == :ok
          assert mod.put(h, :chats, 9, %{id: 9, name: "doomed"}) == :ok
          assert mod.put(h, :chats, 8, %{id: 8, name: "new"}) == :ok
          assert mod.delete(h, :chats, 9) == :ok
          # close/1 must flush pending writes.
          assert mod.close(h) == :ok

          {:ok, h2} = mod.init(opts)

          try do
            assert {:ok, %{id: 7, name: "lucky"}} = mod.get(h2, :chats, 7)
            assert {:ok, %{id: 8, name: "new"}} = mod.get(h2, :chats, 8)
            assert mod.get(h2, :chats, 9) == :error

            assert Enum.sort_by(mod.list(h2, :chats), & &1.id) == [
                     %{id: 7, name: "lucky"},
                     %{id: 8, name: "new"}
                   ]
          after
            mod.close(h2)
          end
        end
      end
    end
  end

  describe "Hotline.Store.RocksDB without the :rocksdb library" do
    if @rocksdb_loaded, do: @describetag(skip: "the :rocksdb library is loaded")

    @tag :tmp_dir
    test "init/1 returns {:error, :rocksdb_not_available} and creates nothing",
         %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "absent.rocksdb")
      assert Store.RocksDB.init(path: path) == {:error, :rocksdb_not_available}
      refute File.exists?(path)
    end
  end
end
