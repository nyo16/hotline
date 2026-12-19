defmodule Hotline.Store.DETS do
  @moduledoc """
  Disk-backed `Hotline.Store` adapter using DETS (part of OTP — zero dependencies).

  This is the **default** backend for `Hotline.ChatRegistry`. Collections share one
  DETS table via composite `{collection, key}` keys.

  ## Durability

  Writes go to the DETS buffer synchronously but the disk flush is **not** done per
  write — an fsync on every update would make a busy caller the throughput ceiling.
  Instead:

    * Periodic flush is delegated to DETS's own `auto_save` (set from
      `:sync_interval`, default `5_000` ms). A `:sync_interval` of `0`/`:infinity`
      disables it.
    * `close/1` always flushes (`:dets.close` syncs), so a clean stop never loses
      data.
    * `sync/1` forces an immediate flush for callers that want a hard durability
      point.

  The table is owned by the DETS server, not by the caller: if the process that
  opened it dies (even with `:kill`), DETS closes the table and flushes its buffer.
  So a crashed or killed *owner process* does not lose writes. What can drop writes
  newer than one `:sync_interval` (not yet flushed by `auto_save`, `sync/1` or
  `close/1`) is the whole VM dying — SIGKILL of the OS process, an OOM kill, or
  power loss.

  ## Data at rest

  Tracked values may be personal data persisted **unencrypted**. On `init/1`:

    * Every directory the adapter has to **create** (the file's directory and any
      missing ancestors) is created with mode `0700`. Directories that already exist
      — `priv/`, `/tmp`, the working directory — are never chmodded.
    * The file is restricted to `0600` right after `:dets.open_file` creates it,
      before any data is written to it.

  If the file's directory already existed, the new file is briefly created at the
  process umask (while still empty) before being tightened. Point `:path` at a
  private, app-owned subdirectory that does not exist yet (e.g.
  `"priv/hotline/chats.dets"`) so it is created `0700`, and apply disk-level
  encryption if the data warrants it. Chmod is best effort: on filesystems without
  POSIX modes it is skipped with a warning.

  ## Legacy migration

  Hotline 0.2.x stored registry rows as `{chat_id, entry}`. Pass
  `migrate_legacy: collection` and `init/1` rewrites every row whose key is not a
  `{collection, key}` tuple to `{{collection, key}, entry}`, logging how many rows it
  migrated. `Hotline.ChatRegistry` does this for its default DETS store.

  ## Options

    * `:path` — DETS file path (**required**)
    * `:sync_interval` — `auto_save` interval in ms (default `5_000`; `0`/`:infinity`
      disables periodic flushing)
    * `:name` — namespace for the DETS table atom (default derived from the path).
      Must be unique per open file within the VM.
    * `:migrate_legacy` — collection to move bare-keyed legacy rows into (default:
      no migration)
  """

  @behaviour Hotline.Store

  require Logger

  @default_sync_interval 5_000

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    sync_interval = Keyword.get(opts, :sync_interval, @default_sync_interval)
    table = opts[:name] || :"hotline_store_dets_#{:erlang.phash2(path)}"
    open_opts = [file: String.to_charlist(path), auto_save: auto_save(sync_interval)]

    with :ok <- Hotline.Store.mkdir_private(Path.dirname(path)),
         {:ok, ^table} <- :dets.open_file(table, open_opts) do
      # Tighten the file before anything is written — values are unencrypted.
      Hotline.Store.chmod_best_effort(path, 0o600)
      migrate_legacy(table, opts[:migrate_legacy])
    end
  end

  @impl true
  def put(table, coll, key, value) do
    :dets.insert(table, {{coll, key}, value})
  end

  @impl true
  def delete(table, coll, key) do
    :dets.delete(table, {coll, key})
  end

  @impl true
  def get(table, coll, key) do
    case :dets.lookup(table, {coll, key}) do
      [{_k, value}] -> {:ok, value}
      [] -> :error
      {:error, _reason} = error -> error
    end
  end

  @impl true
  def list(table, coll) do
    table
    |> :dets.match_object({{coll, :_}, :_})
    |> Enum.map(fn {_k, value} -> value end)
  end

  @impl true
  def keys(table, coll) do
    table
    |> :dets.match({{coll, :"$1"}, :_})
    |> Enum.map(fn [key] -> key end)
  end

  @impl true
  def close(table) do
    # :dets.close/1 flushes pending writes before releasing the file.
    :dets.close(table)
    :ok
  end

  @doc """
  Force an immediate flush of pending writes to disk.

  A hard durability point on top of the periodic `auto_save`. Not part of the
  `Hotline.Store` behaviour — specific to this adapter.
  """
  @spec sync(Hotline.Store.handle()) :: :ok | {:error, term}
  def sync(table), do: :dets.sync(table)

  # A non-positive / :infinity interval disables auto_save, leaving durability to a
  # clean stop (close) or an explicit sync/1.
  defp auto_save(:infinity), do: :infinity
  defp auto_save(ms) when is_integer(ms) and ms > 0, do: ms
  defp auto_save(_), do: :infinity

  defp migrate_legacy(table, nil), do: {:ok, table}

  # Rewrite every row whose key is not a tuple (0.2.x `{chat_id, entry}`) into the
  # `{{coll, key}, entry}` layout, then flush so the migration is durable.
  defp migrate_legacy(table, coll) do
    with {:ok, legacy} <- select_legacy(table),
         :ok <- migrate_rows(table, coll, legacy),
         :ok <- :dets.sync(table) do
      if legacy != [] do
        Logger.info(
          "Hotline.Store.DETS migrated #{length(legacy)} legacy row(s) into #{inspect(coll)}"
        )
      end

      {:ok, table}
    else
      {:error, reason} ->
        :dets.close(table)
        {:error, {:legacy_migration_failed, reason}}
    end
  end

  defp select_legacy(table) do
    case :dets.select(table, [{{:"$1", :_}, [{:not, {:is_tuple, :"$1"}}], [:"$_"]}]) do
      rows when is_list(rows) -> {:ok, rows}
      {:error, _reason} = error -> error
    end
  end

  defp migrate_rows(_table, _coll, []), do: :ok

  defp migrate_rows(table, coll, rows) do
    with :ok <- :dets.insert(table, Enum.map(rows, fn {key, value} -> {{coll, key}, value} end)) do
      Enum.reduce_while(rows, :ok, fn {key, _value}, :ok -> delete_legacy(table, key) end)
    end
  end

  defp delete_legacy(table, key) do
    case :dets.delete(table, key) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end
end
