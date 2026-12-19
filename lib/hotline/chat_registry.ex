defmodule Hotline.ChatRegistry do
  @moduledoc """
  Tracks known chats behind a pluggable durable `Hotline.Store`, with an optional
  in-memory ETS read cache in front.

  Automatically subscribes to PubSub and records chats from incoming updates.
  Survives restarts via the configured store.

  ## Architecture

  Reads (`list/1`, `get/2`, `count/1`) are served **without a GenServer round-trip**.
  By default a per-registry **ETS cache** holds every chat in memory and answers
  reads directly; the GenServer owns the write path, writing each tracked chat
  through to the cache **and** the durable `Store`. At boot the cache is warmed from
  the store.

      updates ─► ChatRegistry ─┬─► ETS cache   (hot reads; optional)
                               └─► Store        (durable: DETS | RocksDB | …)

  Set `cache: false` to drop the in-memory cache. Reads then go straight to the
  store from the calling process — the store handle is published in
  `:persistent_term`, so there is no round-trip through the registry, though the
  backend may serialize reads itself (DETS goes through its table server). Use this with large
  datasets (e.g. RocksDB) where keeping every chat in RAM would defeat the point of
  an on-disk store; the trade-off is that `get/2` becomes a store read and
  `list/1`/`count/1` become full store scans. With `cache: false` the boot-time
  warm-up (a full `Store.list`) is also skipped.

  ## Persistence & durability

  The durable backend is pluggable via the `:store` option — see `Hotline.Store`.
  The default is `Hotline.Store.DETS` (disk-backed, zero-dep). Durability semantics
  (when writes are flushed to disk, crash behavior) are the store's responsibility;
  for the default DETS store, flushing is debounced onto a timer, so a clean stop is
  always durable but a hard kill can drop writes newer than one sync interval. See
  `Hotline.Store.DETS` for details and the data-at-rest security notes.

  The registry traps exits, so a supervisor shutdown runs `terminate/2`, which
  closes the store (flushing it) and removes the read descriptor.

  Each tracked chat is written to the store first and to the cache second. If the
  store write fails, the error is logged and the cache is left unchanged, so the
  cache never holds data the store lost.

  ### `last_seen` granularity

  Every update bumps the chat's `last_seen`. To avoid rewriting the durable record
  on every message, the store write is skipped when nothing but `last_seen` changed
  and the persisted `last_seen` is less than 60 seconds old. The persisted
  `last_seen` is therefore accurate to within 60 seconds; with `cache: true` the
  value returned by `get/2` and `list/1` is exact.

  Upgrading from Hotline 0.2.x: the default DETS store migrates the old
  `{chat_id, entry}` rows in place on first open.

  ## Usage

  Add to your supervision tree (after PubSub):

      # Default: DETS + in-memory cache
      {Hotline.ChatRegistry, dets_path: "priv/hotline/chats.dets"}

      # RocksDB, reading through to the store (no full in-RAM copy):
      {Hotline.ChatRegistry,
        store: {Hotline.Store.RocksDB, path: "priv/hotline/chats.db"},
        cache: false}

  Then query:

      Hotline.ChatRegistry.list()
      Hotline.ChatRegistry.get(7644580464)
      Hotline.ChatRegistry.count()

  ## Options

    * `:store` — `{module, opts}` selecting the durable backend (default:
      `{Hotline.Store.DETS, ...}` built from the legacy options below).
    * `:cache` — keep an in-memory ETS read cache in front of the store
      (default `true`). Set to `false` to read through to the store and avoid a
      full in-RAM copy (recommended for large datasets / RocksDB).
    * `:dets_path` — path for the default DETS store (also `:chat_registry_path`
      app env). Ignored if `:store` is given.
    * `:sync_interval` — flush interval for the default DETS store (also
      `:chat_registry_sync_interval` app env). Ignored if `:store` is given.
    * `:name` — process name (defaults to the module name).
  """

  use GenServer

  @default_dets_path "priv/hotline_chats.dets"
  @default_sync_interval 5_000
  @collection :chats
  # Persist a last_seen-only change at most this often (seconds).
  @last_seen_granularity 60

  require Logger

  # --- Public API (no GenServer bottleneck) ---
  #
  # Reads resolve a small descriptor published in :persistent_term at init. With a
  # cache they hit ETS; without one they read straight from the store handle. Either
  # way there is no round-trip through the GenServer.

  @doc "List all known chats."
  def list(name \\ __MODULE__) do
    case descriptor(name) do
      %{cache: nil, store_mod: store_mod, store: handle} ->
        store_mod.list(handle, @collection)

      %{cache: cache} ->
        cache
        |> :ets.tab2list()
        |> Enum.map(fn {_id, chat, _persisted_last_seen} -> chat end)
    end
  end

  @doc "Get a chat by ID."
  def get(chat_id, name \\ __MODULE__) do
    case descriptor(name) do
      %{cache: nil, store_mod: store_mod, store: handle} ->
        case store_mod.get(handle, @collection, chat_id) do
          {:ok, chat} ->
            chat

          :error ->
            nil

          {:error, reason} ->
            Logger.error(
              "ChatRegistry could not read chat #{inspect(chat_id)}: #{inspect(reason)}"
            )

            nil
        end

      %{cache: cache} ->
        case :ets.lookup(cache, chat_id) do
          [{_id, chat, _persisted_last_seen}] -> chat
          [] -> nil
        end
    end
  end

  @doc """
  Count known chats.

  With `cache: false` this scans the store's keys, which for some backends
  (e.g. RocksDB) is O(n) — avoid calling it on a hot path.
  """
  def count(name \\ __MODULE__) do
    case descriptor(name) do
      %{cache: nil, store_mod: store_mod, store: handle} ->
        length(store_mod.keys(handle, @collection))

      %{cache: cache} ->
        :ets.info(cache, :size)
    end
  end

  @doc "Manually track a chat."
  def track(chat, name \\ __MODULE__) do
    GenServer.cast(name, {:track, chat})
  end

  defp cache_table(name), do: :"#{name}.Cache"

  defp descriptor(name), do: :persistent_term.get({__MODULE__, name})

  # --- GenServer ---

  def start_link(opts \\ []) do
    name = opts[:name] || __MODULE__
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    # Trap exits so a supervisor shutdown runs terminate/2 and closes the store.
    Process.flag(:trap_exit, true)
    name = opts[:name] || __MODULE__
    {store_mod, store_opts} = resolve_store(opts, name)
    cache? = Keyword.get(opts, :cache, true)

    case store_mod.init(store_opts) do
      {:ok, handle} ->
        cache = if cache?, do: build_cache(name, store_mod, handle), else: nil

        # Publish the read descriptor so the public read API can serve requests
        # without a GenServer round-trip (with or without a cache).
        :persistent_term.put(
          {__MODULE__, name},
          %{cache: cache, store_mod: store_mod, store: handle}
        )

        Phoenix.PubSub.subscribe(Hotline.PubSub, "hotline:updates")
        {:ok, %{name: name, cache: cache, store_mod: store_mod, store: handle}}

      {:error, reason} ->
        {:stop, {:store_init_failed, reason}}
    end
  end

  @impl true
  def handle_cast({:track, chat}, state) do
    {:noreply, do_track(chat, state)}
  end

  @impl true
  def handle_info({:hotline_update, update}, state) do
    chat = extract_chat(update)
    state = if chat, do: do_track(chat, state), else: state
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{name: name, store_mod: store_mod, store: handle}) do
    # Unpublish first so no reader picks up a handle that is about to close.
    :persistent_term.erase({__MODULE__, name})
    store_mod.close(handle)
  end

  # --- Internal ---

  # Choose the durable backend. An explicit `{module, opts}` wins; otherwise build
  # the default DETS store from the legacy dets_path/sync_interval options and their
  # app-env fallbacks — so existing configs keep working unchanged.
  defp resolve_store(opts, name) do
    case opts[:store] do
      {module, store_opts} when is_atom(module) and is_list(store_opts) ->
        {module, store_opts}

      nil ->
        path =
          opts[:dets_path] ||
            Application.get_env(:hotline, :chat_registry_path) ||
            @default_dets_path

        sync_interval =
          opts[:sync_interval] ||
            Application.get_env(:hotline, :chat_registry_sync_interval) ||
            @default_sync_interval

        {Hotline.Store.DETS,
         name: :"#{name}.DETS",
         path: path,
         sync_interval: sync_interval,
         migrate_legacy: @collection}
    end
  end

  # Create the ETS read cache and warm it from durable storage. Rows are
  # `{chat_id, entry, persisted_last_seen}` (do_track/2 guarantees an `:id` field on
  # every stored value). The third element is the `last_seen` currently in the
  # store, which can lag the exact one in `entry`. The table is :protected: readers
  # in any process, writes only from the registry.
  defp build_cache(name, store_mod, handle) do
    cache = cache_table(name)
    :ets.new(cache, [:named_table, :set, :protected, read_concurrency: true])

    rows =
      for entry <- store_mod.list(handle, @collection),
          do: {entry.id, entry, Map.get(entry, :last_seen)}

    :ets.insert(cache, rows)
    cache
  end

  # Handles both %Hotline.Types.Chat{} structs (atom keys) and raw maps (atom- or
  # string-keyed) via get_field/2, so there is a single entry shape and one write
  # path: the durable store first, then the ETS cache (when present).
  defp do_track(chat, state) when is_map(chat) do
    id = get_field(chat, :id)

    if id do
      now = System.system_time(:second)

      entry = %{
        id: id,
        type: get_field(chat, :type),
        title: get_field(chat, :title),
        first_name: get_field(chat, :first_name),
        last_name: get_field(chat, :last_name),
        username: get_field(chat, :username),
        last_seen: now
      }

      write(state, entry, persisted(state, id), now)
    end

    state
  end

  defp do_track(_chat, state), do: state

  defp write(%{cache: cache, store_mod: store_mod, store: handle}, entry, persisted, now) do
    if last_seen_only?(entry, persisted, now) do
      # Keep the durable copy; refresh the cache's exact last_seen only.
      {_stored, stored_seen} = persisted
      if cache, do: :ets.insert(cache, {entry.id, entry, stored_seen})
    else
      store_mod.put(handle, @collection, entry.id, entry)
      |> after_put(cache, entry, now)
    end
  end

  defp after_put(:ok, nil, _entry, _now), do: :ok
  defp after_put(:ok, cache, entry, now), do: :ets.insert(cache, {entry.id, entry, now})

  defp after_put({:error, reason}, _cache, entry, _now) do
    Logger.error("ChatRegistry could not persist chat #{inspect(entry.id)}: #{inspect(reason)}")
  end

  # True when nothing but last_seen differs from the stored entry and the stored
  # last_seen is younger than the persistence granularity.
  defp last_seen_only?(entry, {stored, stored_seen}, now) when is_integer(stored_seen) do
    now - stored_seen < @last_seen_granularity and
      Map.delete(stored, :last_seen) == Map.delete(entry, :last_seen)
  end

  defp last_seen_only?(_entry, _persisted, _now), do: false

  # The stored entry and its persisted last_seen, or nil when the chat is not
  # stored yet. A failed read counts as "not stored", so the write is attempted.
  defp persisted(%{cache: nil, store_mod: store_mod, store: handle}, id) do
    case store_mod.get(handle, @collection, id) do
      {:ok, stored} -> {stored, Map.get(stored, :last_seen)}
      :error -> nil
      {:error, _reason} -> nil
    end
  end

  defp persisted(%{cache: cache}, id) do
    case :ets.lookup(cache, id) do
      [{_id, entry, persisted_last_seen}] -> {entry, persisted_last_seen}
      [] -> nil
    end
  end

  # Prefer the atom key, fall back to the string key. Uses Map.get/3's default
  # (which triggers only on an ABSENT key) rather than `||`, so a future field
  # whose legitimate value is `false`/`nil` isn't mistaken for "missing".
  defp get_field(chat, key), do: Map.get(chat, key, Map.get(chat, Atom.to_string(key)))

  defp extract_chat(%{message: %{chat: chat}}) when not is_nil(chat), do: chat
  defp extract_chat(%{edited_message: %{chat: chat}}) when not is_nil(chat), do: chat
  defp extract_chat(%{channel_post: %{chat: chat}}) when not is_nil(chat), do: chat
  defp extract_chat(%{callback_query: %{message: %{chat: chat}}}) when not is_nil(chat), do: chat
  defp extract_chat(_), do: nil
end
