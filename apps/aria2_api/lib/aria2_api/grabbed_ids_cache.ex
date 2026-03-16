defmodule Aria2Api.GrabbedIdsCache do
  @moduledoc """
  Short-lived cache for grabbed download IDs fetched from Servarr history.

  ## Problem

  `filter_by_servarr/2` in the Downloads handler is called three times per Sonarr/Radarr
  poll cycle (`tellActive`, `tellWaiting`, `tellStopped`). Each call previously made a live
  HTTP request to `/api/v3/history/since`, resulting in:

  - **3 Servarr HTTP calls per poll cycle per instance**
  - **~36 calls/minute per Sonarr/Radarr instance** (at the default 5-second poll interval)

  ## Solution

  Cache the `MapSet` of grabbed infohashes per `{url, api_key}` credential pair with a
  short TTL (default: 30 seconds). Within a single poll cycle all three `tell*` calls
  share the same cached result, reducing HTTP calls from 3 to at most 1 per TTL window.

  ## Design

  - ETS-backed with `read_concurrency: true`: `get/2` reads directly from ETS without
    going through the GenServer process, so concurrent HTTP handlers never block each other.
  - Writes (`put/3`) are serialized through the GenServer to prevent race conditions on
    ETS inserts.
  - Stale entries are evicted lazily on read (no background sweeper).
  - TTL is configurable via `Aria2Debrid.Config.grabbed_ids_cache_ttl/0`.

  ## Complexity

  | Operation | Complexity |
  |-----------|-----------|
  | `get/2`   | O(1) — direct ETS lookup, no GenServer call |
  | `put/3`   | O(1) — single ETS insert via GenServer cast |
  | `invalidate/2` | O(1) — single ETS delete via GenServer cast |

  ## Big O Impact

  Per `tell*` call (3 per poll cycle):
  - **Before**: O(H) + 1 Servarr HTTP call every invocation
  - **After**: O(1) ETS lookup on cache hit (within TTL window); O(H) + 1 HTTP call only
    on cache miss (at most once per TTL period per Servarr instance)
  """

  use GenServer

  require Logger

  @table_name :aria2_grabbed_ids_cache

  ## Client API

  @doc """
  Starts the grabbed IDs cache.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the cached `MapSet` of grabbed infohashes for the given credentials,
  or `{:miss, :expired}` / `{:miss, :not_found}` if the entry is absent or stale.

  Reads directly from ETS — no GenServer round-trip, safe for concurrent callers.
  """
  @spec get(String.t(), String.t()) ::
          {:ok, MapSet.t(String.t())} | {:miss, :not_found | :expired}
  def get(url, api_key) do
    key = cache_key(url, api_key)
    ttl = Aria2Debrid.Config.grabbed_ids_cache_ttl()

    case :ets.lookup(@table_name, key) do
      [{^key, mapset, inserted_at}] ->
        age_ms = System.monotonic_time(:millisecond) - inserted_at

        if age_ms <= ttl do
          {:ok, mapset}
        else
          {:miss, :expired}
        end

      [] ->
        {:miss, :not_found}
    end
  end

  @doc """
  Stores a `MapSet` of grabbed infohashes for the given credentials.

  Uses a GenServer cast so the caller is never blocked. The write is serialized
  through the GenServer to prevent concurrent ETS inserts from racing.
  """
  @spec put(String.t(), String.t(), MapSet.t(String.t())) :: :ok
  def put(url, api_key, %MapSet{} = grabbed_ids) do
    GenServer.cast(__MODULE__, {:put, cache_key(url, api_key), grabbed_ids})
  end

  @doc """
  Removes the cached entry for the given credentials.

  Useful when you know the cache is stale (e.g., after a torrent is added).
  """
  @spec invalidate(String.t(), String.t()) :: :ok
  def invalidate(url, api_key) do
    GenServer.cast(__MODULE__, {:delete, cache_key(url, api_key)})
  end

  @doc """
  Returns cache statistics for debugging/monitoring.
  """
  @spec stats() :: %{size: non_neg_integer(), ttl_ms: non_neg_integer()}
  def stats do
    ttl = Aria2Debrid.Config.grabbed_ids_cache_ttl()
    size = :ets.info(@table_name, :size)
    %{size: size, ttl_ms: ttl}
  end

  ## Server Callbacks

  @impl true
  def init(_opts) do
    :ets.new(@table_name, [:named_table, :set, :public, read_concurrency: true])

    ttl_sec = Aria2Debrid.Config.grabbed_ids_cache_ttl() / 1000
    Logger.info("GrabbedIdsCache started (TTL: #{ttl_sec}s)")

    {:ok, %{}}
  end

  @impl true
  def handle_cast({:put, key, grabbed_ids}, state) do
    now = System.monotonic_time(:millisecond)
    :ets.insert(@table_name, {key, grabbed_ids, now})
    {:noreply, state}
  end

  @impl true
  def handle_cast({:delete, key}, state) do
    :ets.delete(@table_name, key)
    {:noreply, state}
  end

  ## Private

  # Cache key is the raw {url, api_key} tuple stored in ETS — not written to logs,
  # so no need to hash. Normalise the URL to match CredentialCache semantics.
  defp cache_key(url, api_key) do
    normalized = url |> String.downcase() |> String.trim_trailing("/")
    {normalized, api_key}
  end
end
