defmodule Hotline.Store do
  @moduledoc """
  Behaviour for a pluggable key/value persistence backend.

  A `Store` is a generic keyed collection store — deliberately **not**
  registry-specific, so different callers (currently `Hotline.ChatRegistry`, and
  potentially flow state later) can persist through the same contract by using a
  different `collection`.

  ## The contract

  The contract is intentionally key/value only:

    * `init/1`   — open/allocate the backend, returns an opaque handle
    * `put/4`    — upsert a value under `{collection, key}`
    * `delete/3` — remove a key
    * `get/3`    — read a single value
    * `list/2`   — all values in a collection (used to warm a read cache at boot)
    * `keys/2`   — all keys in a collection
    * `close/1`  — flush and release the backend

  Rich querying / analytics is **out of scope** — do that against your own
  SQL database directly. Keeping the contract minimal is what lets every backend,
  from in-memory ETS to Postgres, implement it identically.

  ## The handle

  `init/1` returns an opaque `handle` that is threaded back into every other
  callback. Its shape is the adapter's business (an ETS tid, a DETS table name, a
  database reference, an `Ecto.Repo` + table, …). Callers must treat it as opaque.

  ## Durability

  Durability semantics are the adapter's responsibility, not the caller's. A
  backend may flush on every write, on a timer, or only on `close/1` — see each
  adapter's docs. `close/1` must always flush pending writes on a clean stop.

  ## Results and errors

  `put/4` and `delete/3` return `:ok` or `{:error, reason}`; `get/3` returns
  `{:ok, value}`, `:error` (not found) or `{:error, reason}`. Adapters report I/O
  failures through these tuples and never raise on them, so a caller can log a failed
  write and keep running.

  ## Concurrency

    * `get/3`, `list/2` and `keys/2` must be safe to call from **any** process,
      concurrently. `Hotline.ChatRegistry` with `cache: false` calls them directly
      from reader processes, so a handle must not be tied to its owner for reads.
    * `put/4`, `delete/3` and `close/1` are called only from the process that called
      `init/1`, which owns the handle.

  ## Bundled adapters

    * `Hotline.Store.ETS`     — in-memory, zero-dep (non-persistent; tests/reference)
    * `Hotline.Store.DETS`    — disk-backed, zero-dep (the default)
    * `Hotline.Store.RocksDB` — LSM key/value, high write throughput (optional `:rocksdb`)
  """

  @type coll :: atom
  @type handle :: term
  @type key :: term
  @type value :: map

  @callback init(opts :: keyword) :: {:ok, handle} | {:error, term}
  @callback put(handle, coll, key, value) :: :ok | {:error, term}
  @callback delete(handle, coll, key) :: :ok | {:error, term}
  @callback get(handle, coll, key) :: {:ok, value} | :error | {:error, term}
  @callback list(handle, coll) :: [value]
  @callback keys(handle, coll) :: [key]
  @callback close(handle) :: :ok

  require Logger

  # Shared by the disk-backed adapters. Creates `dir` and any missing ancestors one
  # at a time, restricting ONLY the directories created here to 0700. A directory
  # that already exists (`priv/`, `/tmp`, `.`) keeps its mode.
  @doc false
  @spec mkdir_private(Path.t()) :: :ok | {:error, term}
  def mkdir_private(dir) do
    dir
    |> Path.expand()
    |> missing_dirs([])
    |> Enum.reduce_while(:ok, fn missing, :ok ->
      case File.mkdir(missing) do
        :ok ->
          chmod_best_effort(missing, 0o700)
          {:cont, :ok}

        # Created concurrently by someone else: not ours, leave its mode alone.
        {:error, :eexist} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # Missing directories from the outermost ancestor down to `dir`.
  defp missing_dirs(dir, acc) do
    parent = Path.dirname(dir)

    if File.dir?(dir) or parent == dir,
      do: acc,
      else: missing_dirs(parent, [dir | acc])
  end

  # Best effort: File.chmod returns {:error, :enotsup} on filesystems without POSIX
  # modes (e.g. Windows); warn rather than fail the store there.
  @doc false
  @spec chmod_best_effort(Path.t(), non_neg_integer) :: :ok
  def chmod_best_effort(path, mode) do
    case File.chmod(path, mode) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Hotline.Store could not restrict permissions on #{path} " <>
            "(#{inspect(reason)}); ensure it is stored in a private, app-owned directory."
        )
    end
  end
end
