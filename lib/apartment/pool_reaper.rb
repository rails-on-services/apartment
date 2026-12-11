# frozen_string_literal: true

require 'concurrent'
require_relative 'instrumentation'

module Apartment
  # Evicts idle and excess tenant pools on a background timer.
  # Complementary to ActiveRecord's ConnectionPool::Reaper which handles
  # intra-pool connection reaping — this handles inter-pool (tenant) eviction.
  class PoolReaper # rubocop:disable Metrics/ClassLength
    # Seconds a pool stays protected after its insert while it has no connection
    # yet: the window between building a pool and its creator's first checkout,
    # normally microseconds to milliseconds. The limit is there to free a pool
    # that is resolved and never checked out, which holds no connection; a
    # creator slower than this to check out loses the protection, as before it
    # existed. Fixed rather than configurable. See
    # docs/designs/pool-admission-control.md (#530).
    FIRST_CHECKOUT_GRACE = 5

    # Reap cadence (seconds) and the idle window (seconds) a pool must exceed
    # before it is eligible for idle eviction. Decoupled so a deployment can
    # reap frequently without shrinking the idle window. Exposed for
    # introspection and wiring assertions.
    attr_reader :interval, :idle_timeout

    # True when Rails' transactional-fixture machinery has pinned the pool
    # (ConnectionPool#pin_connection!, Rails 7.1+). Evicting or discarding a
    # pinned pool strands the fixture transaction; teardown then errors or
    # marks the DB dirty. ActiveRecord exposes no public predicate, so we
    # read the ivar it sets. TOCTOU caveat applies — see docs/testing.md
    # "Pool lifecycle in tests".
    #
    # Exposed as a class method so {Apartment.reset_tenant_pools!} can reuse
    # the same primitive without instantiating a reaper.
    def self.pool_pinned?(pool)
      return false unless pool&.instance_variable_defined?(:@pinned_connection)

      !pool.instance_variable_get(:@pinned_connection).nil?
    end

    def initialize(pool_manager:, interval:, idle_timeout:, max_total: nil,
                   default_tenant: nil, shard_key_prefix: nil, on_evict: nil,
                   overflow_policy: :evict_idle)
      raise(ArgumentError, 'interval must be a positive number') unless interval.is_a?(Numeric) && interval.positive?
      unless idle_timeout.is_a?(Numeric) && idle_timeout.positive?
        raise(ArgumentError, 'idle_timeout must be a positive number')
      end
      if max_total && (!max_total.is_a?(Integer) || max_total < 1)
        raise(ArgumentError, 'max_total must be a positive integer or nil')
      end

      @pool_manager = pool_manager
      @interval = interval
      @idle_timeout = idle_timeout
      @max_total = max_total
      @default_tenant = default_tenant
      @shard_key_prefix = shard_key_prefix
      @on_evict = on_evict
      @overflow_policy = overflow_policy
      @mutex = Mutex.new
      @timer = nil
    end

    # Synchronously enforce max_total before a new tenant pool is admitted.
    # Called by {PoolManager#fetch_or_create} under its creation lock (so the
    # capacity check, eviction, and insert are atomic w.r.t. other creators).
    # Evicts LRU idle (non-protected, non-default) pools until there is room for
    # one more; if none can be freed, applies the overflow policy. A no-op when
    # no cap is configured. See docs/designs/pool-admission-control.md.
    def admit!(incoming_tenant_key)
      return unless @max_total

      # Reset per scan: the tally that matters is the one from the pass that
      # gave up, not a sum over passes that each evicted something.
      skipped = in_use_breakdown = nil
      loop do
        break if @pool_manager.total_pools < @max_total

        skipped = { pinned: 0, in_use: 0, default: 0, pending: 0 }
        in_use_breakdown = { leased: 0, open_transaction: 0 }
        break unless evict_one_for_admission(incoming_tenant_key, skipped, in_use_breakdown)
      end
      return if @pool_manager.total_pools < @max_total

      apply_overflow_policy(skipped, in_use_breakdown)
    end

    def start
      @mutex.synchronize do
        stop_internal
        @timer = Concurrent::TimerTask.new(execution_interval: @interval) { reap }
        @timer.execute
      end
      self
    end

    def stop
      @mutex.synchronize { stop_internal }
    end

    def running?
      @mutex.synchronize { @timer&.running? || false }
    end

    # Perform one synchronous eviction pass (idle + LRU).
    # Returns the total number of pools evicted.
    # Called by the background timer and by CLI `pool evict`.
    def run_cycle
      count = 0
      count += evict_idle
      count += evict_lru if @max_total
      count
    rescue Apartment::ApartmentError => e
      warn "[Apartment::PoolReaper] #{e.class}: #{e.message}"
      0
    rescue StandardError => e
      warn "[Apartment::PoolReaper] Unexpected error: #{e.class}: #{e.message}"
      warn e.backtrace&.first(5)&.join("\n") if e.backtrace
      0
    end

    private

    def stop_internal
      return unless @timer

      @timer.shutdown
      @timer.wait_for_termination(5)
      @timer = nil
    end

    def reap
      run_cycle
    end

    def evict_idle
      count = 0
      @pool_manager.idle_tenants(timeout: @idle_timeout).each do |tenant|
        next if default_tenant_pool?(tenant)
        next if protected_pool?(tenant, eviction_reason: :idle)

        count += 1 if evict_tenant(tenant, reason: :idle)
      rescue StandardError => e
        warn "[Apartment::PoolReaper] Failed to evict tenant #{tenant}: #{e.class}: #{e.message}"
      end
      count
    end

    # Single eviction primitive shared by the timer paths (idle/LRU) and the
    # synchronous admission path: drop from the manager, deregister from AR's
    # ConnectionHandler (which disconnects the pool), instrument, and fire the
    # on_evict hook. The +reason+ flows into the :evict event payload.
    def evict_tenant(tenant, reason:)
      # The timer (no lock) and admission (under @create_mutex) use different
      # locks, so both can target the same idle tenant. The loser's remove
      # returns nil — bail before firing a duplicate :evict event or calling
      # on_evict with a nil pool.
      return nil unless (pool = @pool_manager.remove(tenant))

      # We removed the pool ourselves, so deregister_shard's own removal returns nil
      # and it has nothing left to disconnect. AR disconnects only a pool it still
      # finds registered, so a pool that has drifted out of AR's handler would leak
      # its backend unless we close it here. See docs/designs/out-of-band-tenant-ddl.md.
      Apartment.disconnect_removed_pool(pool, tenant)
      deregister_from_ar_handler(tenant)
      Instrumentation.instrument_isolated(:evict, tenant: tenant, reason: reason)
      @on_evict&.call(tenant, pool)
      pool
    end

    # Evict the single LRU evictable pool to make room for an incoming one,
    # skipping the incoming key, the default tenant, and pinned, in-use, and
    # pending pools.
    # Returns the evicted tenant key, or nil if nothing is evictable.
    #
    # Tallies protected candidates into +skipped+ instead of emitting a
    # per-candidate :skip_evict. This scan walks every pool and runs on every
    # cold create, so a per-candidate event is quadratic in the pool count: a
    # measured breach that reached 477 pools emitted ~218k of them, each one
    # eagerly walking that pool's connection array twice to build a payload.
    # The aggregate lands on :cap_unmet once per admission instead. The timer
    # paths keep their per-candidate events — there the scan is once per reap
    # cycle, and "this tenant has been skipped for N cycles" is the signal.
    # Each :in_use candidate is also tallied into +in_use_breakdown+, so the two
    # always sum to skipped[:in_use].
    def evict_one_for_admission(incoming_tenant_key, skipped, in_use_breakdown)
      @pool_manager.lru_tenants(count: @pool_manager.total_pools).each do |tenant|
        next if tenant == incoming_tenant_key

        # Tallied, not silently skipped: a breach caused entirely by default
        # pools would otherwise report "nothing protected" beside a cap that
        # could not be met. The four buckets plus the incoming key account
        # for every candidate the scan saw.
        if default_tenant_pool?(tenant)
          skipped[:default] += 1
          next
        end

        pool = @pool_manager.peek(tenant)
        if (reason = protection_reason(pool, tenant))
          # Classify before counting either: a raise here reaches the rescue
          # below with neither tally moved, so the breakdown cannot fall short.
          kind = in_use_kind(pool) if reason == :in_use
          skipped[reason] += 1
          in_use_breakdown[kind] += 1 if kind
          next
        end

        evict_tenant(tenant, reason: :admission)
        return tenant
      rescue StandardError => e
        warn "[Apartment::PoolReaper] Failed to evict tenant #{tenant} for admission: #{e.class}: #{e.message}"
      end
      nil
    end

    # Applied when the cap can't be met by eviction (every other pool is pinned
    # or in use). :evict_idle degrades to a soft cap — allow the new pool, surface
    # the breach via :cap_unmet. :raise fails the admission so the caller sheds
    # load. See docs/designs/pool-admission-control.md.
    def apply_overflow_policy(skipped = nil, in_use_breakdown = nil)
      current = @pool_manager.total_pools
      case @overflow_policy
      when :raise
        raise(Apartment::PoolCapacityReached.new(max_total: @max_total, current: current))
      else
        payload = { max_total: @max_total, current: current, unevicted: 1 }
        payload[:skipped] = skipped if skipped
        payload[:in_use_breakdown] = in_use_breakdown if in_use_breakdown
        Instrumentation.instrument_isolated(:cap_unmet, payload)
      end
    end

    def evict_lru
      total = @pool_manager.total_pools
      excess = total - @max_total
      return 0 if excess <= 0

      evicted = perform_lru_eviction(excess, total)

      if evicted < excess
        Instrumentation.instrument_isolated(:cap_unmet,
                                            max_total: @max_total,
                                            current: total - evicted,
                                            unevicted: excess - evicted)
      end

      evicted
    end

    # The LRU loop body, factored out so evict_lru reads as "evict up to
    # excess, then report the cap if we couldn't get there."
    def perform_lru_eviction(excess, candidate_count)
      evicted = 0
      @pool_manager.lru_tenants(count: candidate_count).each do |tenant|
        break if evicted >= excess
        next if default_tenant_pool?(tenant)
        next if protected_pool?(tenant, eviction_reason: :lru)

        evicted += 1 if evict_tenant(tenant, reason: :lru)
      rescue StandardError => e
        warn "[Apartment::PoolReaper] Failed to evict tenant #{tenant}: #{e.class}: #{e.message}"
      end
      evicted
    end

    def deregister_from_ar_handler(tenant)
      Apartment.deregister_shard(tenant)
    end

    def default_tenant_pool?(pool_key)
      return false unless @default_tenant

      pool_key == @default_tenant || pool_key.start_with?("#{@default_tenant}:")
    end

    # Returns true and emits :skip_evict if the candidate pool is currently
    # protected. Used as a single guard for both eviction paths.
    def protected_pool?(tenant, eviction_reason:)
      pool = @pool_manager.peek(tenant)
      return false unless (reason = protection_reason(pool, tenant))

      instrument_skip(reason: reason, tenant: tenant, eviction_reason: eviction_reason, pool: pool)
      true
    end

    # Why this pool cannot be evicted right now (:pinned / :in_use / :pending),
    # or nil when it can. Split out of protected_pool? so the admission scan can
    # classify a candidate without paying for instrumentation — see
    # evict_one_for_admission.
    #
    # :pending is read before :in_use on purpose. Each reads the pool's
    # connections separately, and the creator can adopt and lease its first
    # connection between the two reads. Read the other way round, the first
    # read saw no lease and the second saw a connection, so neither guard held
    # and the pool was evicted mid-checkout. In this order a read that sees the
    # connection falls through to the :in_use read, which sees it leased.
    def protection_reason(pool, tenant)
      return :pinned if pool_pinned?(pool)
      return :pending if awaiting_first_checkout?(pool, tenant)
      return :in_use if pool_in_use?(pool)

      nil
    end

    # A pool built moments ago with no connection yet: its creator has resolved
    # it and not yet leased from it. Evicting it fails that first checkout, or
    # takes back the connection the checkout is opening (#530). ActiveRecord
    # adds a pool's first connection and leases it in one synchronized step, so
    # the pool reads :in_use the moment it stops reading :pending. The insert
    # time is checked first, so older candidates cost no connections read.
    def awaiting_first_checkout?(pool, tenant)
      @pool_manager.created_within?(tenant, FIRST_CHECKOUT_GRACE) &&
        pool.respond_to?(:connections) && pool.connections.empty?
    end

    # Which kind of :in_use an admission candidate is, for cap_unmet's
    # in_use_breakdown. An open transaction outranks a lease: the transaction is
    # work in flight (or abandoned mid-transaction) whether or not its
    # connection is still leased, while a lease with no transaction open is what
    # a fan-out that never releases leaves behind. Called only on a pool that
    # protection_reason classed :in_use, so it always answers one of the two.
    # The respond_to? guard matches instrument_skip's.
    def in_use_kind(pool)
      return :leased unless pool.respond_to?(:connections)

      in_transaction = pool.connections.any? do |conn|
        conn.respond_to?(:open_transactions) && conn.open_transactions.positive?
      end
      in_transaction ? :open_transaction : :leased
    end

    # Instance-side wrapper around the class predicate; kept for callers
    # (and specs) that already hold a reaper instance.
    def pool_pinned?(pool)
      self.class.pool_pinned?(pool)
    end

    # True when at least one connection is leased or holds an open
    # transaction (long migration, batch job, unpinned fixture tx). Forcing
    # eviction would potentially orphan that work, so skip and let the next
    # reap cycle re-evaluate. See docs/testing.md for the server-side-cursor
    # case this misses.
    def pool_in_use?(pool) = Apartment.pool_in_use?(pool)

    # Build and emit the :skip_evict payload. :pinned is a binary state
    # with nothing useful to surface; :in_use carries busy_connections and
    # open_transactions so a tenant skipped for many cycles is diagnosable
    # from instrumentation alone.
    def instrument_skip(reason:, tenant:, eviction_reason:, pool:)
      payload = { tenant: tenant, reason: reason, eviction_reason: eviction_reason }
      if reason == :in_use && pool.respond_to?(:connections)
        payload[:busy_connections] = pool.connections.count do |c|
          c.respond_to?(:in_use?) && c.in_use?
        end
        payload[:open_transactions] = pool.connections.sum do |c|
          c.respond_to?(:open_transactions) ? c.open_transactions : 0
        end
      end
      Instrumentation.instrument(:skip_evict, payload)
    end
  end
end
