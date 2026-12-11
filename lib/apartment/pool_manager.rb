# frozen_string_literal: true

require 'concurrent'
require_relative 'instrumentation'

module Apartment
  class PoolManager
    # Set by Apartment.configure to the PoolReaper when max_total_connections is
    # configured. nil (no cap) keeps the lock-free compute_if_absent fast path.
    attr_accessor :admission_controller

    def initialize
      @pools = Concurrent::Map.new
      @timestamps = Concurrent::Map.new
      # [pool, monotonic time] for each pool's insert. Separate from @timestamps,
      # which every #get refreshes: PoolReaper protects a pool for a few seconds
      # after its insert, until its first checkout, and reuse must not extend
      # that. The pool is kept so #remove forgets only its own entry.
      @created_at = Concurrent::Map.new
      @create_mutex = Mutex.new
      @admission_controller = nil
    end

    # Fetch an existing pool or create one via the block.
    # Timestamp is updated after pool creation to avoid orphaned timestamps if the block raises.
    # When an admission controller is wired (a cap is configured), cold creates
    # go through the bounded path so the pool count cannot exceed max_total.
    def fetch_or_create(tenant_key, &)
      return fetch_or_admit(tenant_key, &) if @admission_controller

      created = false
      pool = @pools.compute_if_absent(tenant_key) do
        created = true
        yield.tap { |new_pool| record_insert(tenant_key, new_pool) }
      end
      touch(tenant_key)
      instrument_pool_create(tenant_key) if created
      pool
    end

    def get(tenant_key)
      pool = @pools[tenant_key]
      touch(tenant_key) if pool
      pool
    end

    # Read a pool without updating its idle timestamp. PoolReaper uses this
    # to inspect an eviction candidate; +get+ would reset the very idleness
    # the reaper is measuring.
    def peek(tenant_key)
      @pools[tenant_key]
    end

    # True when +tenant_key+'s pool was inserted less than +seconds+ ago. Reuse
    # does not reset it; removing the pool forgets it.
    def created_within?(tenant_key, seconds)
      _pool, inserted_at = @created_at[tenant_key]
      !inserted_at.nil? && monotonic_now - inserted_at < seconds
    end

    # Delete pool first, then timestamp. This ordering prevents a concurrent
    # #get from orphaning a timestamp (get checks @pools, skips touch if absent).
    #
    # @api private
    # Forgetting a pool here is only HALF of discarding it — the pool stays
    # registered in AR's ConnectionHandler, leaking the registration and a live
    # backend if the tenant is never re-accessed. Callers outside the gem want
    # Apartment.deregister_shard (one pool) or Apartment.reset_tenant_pools! (all).
    # These mutators also bypass PoolReaper's in-use guard: they will drop a pool
    # with a checked-out connection or an open transaction.
    # See docs/designs/out-of-band-tenant-ddl.md.
    #
    # ACCEPTED LIMITATION, the check-then-act race. A caller that guards a discard with
    # Apartment.pool_in_use? — AbstractAdapter#discard_ddl_role_pool is the one in the
    # gem — reads "not in use" and then calls Apartment.deregister_shard, and another
    # thread can lease a connection from that pool in between. The guard narrows the
    # window; it does not close it.
    #
    # It cannot be closed here. Leasing does not go through this map: a thread that
    # already holds the pool object leases from the object directly, so no lock this
    # class could take would serialize the two. Closing it would need a lock inside
    # ActiveRecord's pool, which is not ours to add.
    #
    # Two things bound the exposure. Migrator leases eagerly rather than lazily, which
    # its own comment explains as closing a capture->lease window — so the pool a
    # migration will use is already in use by the time a concurrent discard could look
    # at it. And #evict_by_role, which Migrator calls at the end of a run, has no in-use
    # check at all: the race class is pre-existing and strictly wider there, so a guarded
    # discard is an improvement on the surrounding code rather than a new hazard.
    def remove(tenant_key)
      pool = @pools.delete(tenant_key)
      @timestamps.delete(tenant_key)
      forget_insert(tenant_key, pool) if pool
      pool
    end

    # @api private — see #remove.
    def remove_tenant(tenant)
      prefix = "#{tenant}:"
      removed = []
      @pools.each_key do |key|
        next unless key.start_with?(prefix)

        pool = remove(key)
        removed << [key, pool] if pool
      end
      removed
    end

    # @api private — see #remove.
    def evict_by_role(role)
      suffix = ":#{role}"
      removed = []
      @pools.each_key do |key|
        next unless key.end_with?(suffix)

        pool = remove(key)
        removed << [key, pool] if pool
      end
      removed
    end

    def tracked?(tenant_key)
      @pools.key?(tenant_key)
    end

    # Returns stats for a tenant pool. Follows ActiveRecord's convention of
    # exposing computed durations (seconds_idle) rather than raw monotonic
    # timestamps, which are meaningless outside the process.
    def stats_for(tenant_key)
      return nil unless tracked?(tenant_key)

      { seconds_idle: monotonic_now - @timestamps[tenant_key] }
    end

    def idle_tenants(timeout:)
      cutoff = monotonic_now - timeout
      @timestamps.each_pair.filter_map { |key, ts| key if ts < cutoff }
    end

    def lru_tenants(count:)
      @timestamps.each_pair
        .sort_by { |_, ts| ts }
        .first(count)
        .map(&:first)
    end

    # O(1) pool count. Separate from #stats because the admission path asks for
    # the count on every cold create, and #stats answers by materializing the
    # full key array — garbage proportional to the pool count, at exactly the
    # moment the pool count is the problem.
    def total_pools
      @pools.size
    end

    # Basic stats. Full observability (per-tenant breakdown, connection
    # counts, eviction counters) deferred to Phase 3.
    def stats
      {
        total_pools: total_pools,
        tenants: @pools.keys,
      }
    end

    # Yields each tracked pool as +[tenant_key, pool]+. Snapshot semantics
    # follow Concurrent::Map#each_pair: keys observed during iteration are
    # those present at the time the iterator visits them. Read-only; do not
    # mutate the manager from inside the block.
    def each_pair(&)
      @pools.each_pair(&)
    end

    # Disconnect all pools before clearing to prevent connection leaks.
    # Each pool's disconnect! is individually rescued so one broken pool
    # doesn't prevent cleanup of others.
    def clear
      @pools.each_pair do |key, pool|
        pool.disconnect! if pool.respond_to?(:disconnect!)
      rescue StandardError => e
        warn "[Apartment::PoolManager] Failed to disconnect pool '#{key}': #{e.class}: #{e.message}"
      end
      @pools.clear
      @timestamps.clear
      @created_at.clear
    end

    private

    # Capacity-bounded creation path. Serializes cold creates so the admission
    # controller's capacity check + eviction + insert is atomic across creators;
    # the new pool is only inserted after admit! confirms (or makes) room. The
    # hot path (existing pool) stays lock-free in fetch_or_create. Establishing
    # the connection under the lock is deliberate: it serializes only cold
    # creates (once per tenant per worker) — the price of a hard count bound.
    def fetch_or_admit(tenant_key)
      existing = @pools[tenant_key]
      return touch_and_return(tenant_key, existing) if existing

      pool = @create_mutex.synchronize do
        cached = @pools[tenant_key]
        return touch_and_return(tenant_key, cached) if cached

        @admission_controller.admit!(tenant_key)
        new_pool = yield
        record_insert(tenant_key, new_pool)
        @pools[tenant_key] = new_pool
        # Stamped under the lock that inserted it, unlike the uncapped path, so a
        # later admission never counts this pool in current while its LRU scan,
        # which reads timestamps, cannot see it.
        touch_and_return(tenant_key, new_pool)
      end
      instrument_pool_create(tenant_key)
      pool
    end

    # Fired once per cold create, after the pool is tracked and outside the
    # creation lock (the map's write lock uncapped, @create_mutex capped), so a
    # slow subscriber does not hold up every other creator, and one that
    # resolves another pool gets no ThreadError from a recursive lock. It runs
    # on the caller's thread before the caller has leased the new pool, so a
    # subscriber records the event and returns. An admission one triggers skips
    # the new pool while it is pending (PoolReaper::FIRST_CHECKOUT_GRACE).
    # +tenant:+ is the pool key, as on evict. A raising subscriber is warned,
    # not raised: the pool is already tracked.
    def instrument_pool_create(tenant_key)
      Instrumentation.instrument_isolated(:pool_create, tenant: tenant_key)
    end

    # Before the insert, so a pool is never visible without its insert time.
    def record_insert(tenant_key, pool)
      @created_at[tenant_key] = [pool, monotonic_now].freeze
    end

    # Only if the entry is the removed pool's. The reaper's timer path removes
    # without the creation lock, so a replacement can record its own insert
    # between this remove's pool delete and this call; deleting by key alone
    # would strip the replacement's protection.
    def forget_insert(tenant_key, pool)
      @created_at.compute_if_present(tenant_key) do |entry|
        entry.first.equal?(pool) ? nil : entry
      end
    end

    def touch_and_return(tenant_key, pool)
      touch(tenant_key)
      pool
    end

    def touch(tenant_key)
      @timestamps[tenant_key] = monotonic_now
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
