defmodule Aria2Api.GrabbedIdsCacheTest do
  @moduledoc """
  Tests for the GrabbedIdsCache GenServer.

  Tests run against the shared cache instance started by the application.
  Each test uses unique URLs/keys to avoid cross-test interference, since
  the cache is not reset between tests.
  """
  use ExUnit.Case, async: false

  alias Aria2Api.GrabbedIdsCache

  @url "http://sonarr-cache-test.internal:8989"
  @api_key "test-grabbed-cache-key"

  describe "get/2" do
    test "returns {:miss, :not_found} for an uncached key" do
      result = GrabbedIdsCache.get("http://never-cached.example.com", "some-key")
      assert result == {:miss, :not_found}
    end

    test "returns {:ok, mapset} immediately after put/3" do
      url = "http://sonarr-get-test.example.com"
      key = "get-test-key"
      ids = MapSet.new(["aabbccdd", "11223344"])

      GrabbedIdsCache.put(url, key, ids)
      # cast is async — flush the GenServer mailbox before reading
      :sys.get_state(GrabbedIdsCache)

      assert {:ok, ^ids} = GrabbedIdsCache.get(url, key)
    end

    test "is case-insensitive and trailing-slash tolerant for URL" do
      url1 = "http://sonarr-case-test.example.com/"
      url2 = "HTTP://SONARR-CASE-TEST.EXAMPLE.COM"
      key = "case-test-key"
      ids = MapSet.new(["deadbeef"])

      GrabbedIdsCache.put(url1, key, ids)
      :sys.get_state(GrabbedIdsCache)

      assert {:ok, ^ids} = GrabbedIdsCache.get(url2, key)
    end

    test "different API keys are stored as separate entries" do
      url = "http://sonarr-multikey.example.com"
      ids_a = MapSet.new(["aaaa"])
      ids_b = MapSet.new(["bbbb"])

      GrabbedIdsCache.put(url, "key-a", ids_a)
      GrabbedIdsCache.put(url, "key-b", ids_b)
      :sys.get_state(GrabbedIdsCache)

      assert {:ok, ^ids_a} = GrabbedIdsCache.get(url, "key-a")
      assert {:ok, ^ids_b} = GrabbedIdsCache.get(url, "key-b")
    end

    test "treats different URLs as separate entries" do
      ids_1 = MapSet.new(["1111"])
      ids_2 = MapSet.new(["2222"])

      GrabbedIdsCache.put("http://sonarr-urltest-1.example.com", "shared-key", ids_1)
      GrabbedIdsCache.put("http://sonarr-urltest-2.example.com", "shared-key", ids_2)
      :sys.get_state(GrabbedIdsCache)

      assert {:ok, ^ids_1} =
               GrabbedIdsCache.get("http://sonarr-urltest-1.example.com", "shared-key")

      assert {:ok, ^ids_2} =
               GrabbedIdsCache.get("http://sonarr-urltest-2.example.com", "shared-key")
    end

    test "returns {:miss, :expired} when the entry is older than the TTL" do
      url = "http://sonarr-ttl-test.example.com"
      key = "ttl-test-key"
      ids = MapSet.new(["cccccccc"])

      # Manually insert an entry with an old timestamp (2 minutes ago)
      table = :aria2_grabbed_ids_cache
      cache_key = {String.downcase(url), key}
      old_ts = System.monotonic_time(:millisecond) - :timer.minutes(2)
      :ets.insert(table, {cache_key, ids, old_ts})

      assert {:miss, :expired} = GrabbedIdsCache.get(url, key)
    end
  end

  describe "put/3" do
    test "overwrites an existing entry" do
      url = "http://sonarr-overwrite.example.com"
      key = "overwrite-key"
      ids_v1 = MapSet.new(["v1hash"])
      ids_v2 = MapSet.new(["v2hash"])

      GrabbedIdsCache.put(url, key, ids_v1)
      :sys.get_state(GrabbedIdsCache)
      assert {:ok, ^ids_v1} = GrabbedIdsCache.get(url, key)

      GrabbedIdsCache.put(url, key, ids_v2)
      :sys.get_state(GrabbedIdsCache)
      assert {:ok, ^ids_v2} = GrabbedIdsCache.get(url, key)
    end

    test "stores an empty MapSet" do
      url = "http://sonarr-empty.example.com"
      key = "empty-key"
      empty = MapSet.new()

      GrabbedIdsCache.put(url, key, empty)
      :sys.get_state(GrabbedIdsCache)

      assert {:ok, ^empty} = GrabbedIdsCache.get(url, key)
    end
  end

  describe "invalidate/2" do
    test "removes a cached entry" do
      url = "http://sonarr-invalidate.example.com"
      key = "invalidate-key"
      ids = MapSet.new(["todelete"])

      GrabbedIdsCache.put(url, key, ids)
      :sys.get_state(GrabbedIdsCache)
      assert {:ok, _} = GrabbedIdsCache.get(url, key)

      GrabbedIdsCache.invalidate(url, key)
      :sys.get_state(GrabbedIdsCache)

      assert {:miss, :not_found} = GrabbedIdsCache.get(url, key)
    end

    test "is a no-op for a key that does not exist" do
      assert :ok = GrabbedIdsCache.invalidate("http://no-such-host.example.com", "no-such-key")
    end
  end

  describe "stats/0" do
    test "returns size and ttl_ms" do
      GrabbedIdsCache.put(@url, @api_key, MapSet.new(["statshash"]))
      :sys.get_state(GrabbedIdsCache)

      stats = GrabbedIdsCache.stats()

      assert is_integer(stats.size)
      assert stats.size > 0
      assert is_integer(stats.ttl_ms)
      assert stats.ttl_ms > 0
    end
  end
end
