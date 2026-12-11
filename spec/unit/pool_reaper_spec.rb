# frozen_string_literal: true

require 'spec_helper'

RSpec.describe(Apartment::PoolReaper) do
  let(:pool_manager) { Apartment::PoolManager.new }
  let(:disconnect_calls) { Concurrent::Array.new }
  let(:on_evict) { ->(tenant, _pool) { disconnect_calls << tenant } }
  let(:reaper) do
    described_class.new(
      pool_manager: pool_manager,
      interval: 0.05,
      idle_timeout: 1,
      on_evict: on_evict
    )
  end

  after { reaper.stop if reaper.running? }

  describe '#initialize' do
    it 'creates without starting the timer' do
      expect(reaper).not_to(be_running)
    end

    it 'raises ArgumentError for zero interval' do
      expect do
        described_class.new(pool_manager: pool_manager, interval: 0, idle_timeout: 1)
      end.to(raise_error(ArgumentError, /interval/))
    end

    it 'raises ArgumentError for negative idle_timeout' do
      expect do
        described_class.new(pool_manager: pool_manager, interval: 1, idle_timeout: -1)
      end.to(raise_error(ArgumentError, /idle_timeout/))
    end

    it 'raises ArgumentError for non-positive max_total' do
      expect do
        described_class.new(pool_manager: pool_manager, interval: 1, idle_timeout: 1, max_total: 0)
      end.to(raise_error(ArgumentError, /max_total/))
    end
  end

  describe '#start / #stop' do
    it 'can start and stop without error' do
      reaper.start
      expect(reaper).to(be_running)
      reaper.stop
      expect(reaper).not_to(be_running)
    end

    it 'stop is idempotent when not running' do
      expect { reaper.stop }.not_to(raise_error)
      expect(reaper).not_to(be_running)
    end
  end

  describe 'double start' do
    it 'stops the previous timer before starting a new one' do
      reaper.start
      expect(reaper).to(be_running)

      # Start again — should not leak the old timer
      reaper.start
      expect(reaper).to(be_running)
      reaper.stop
      expect(reaper).not_to(be_running)
    end
  end

  describe 'idle eviction' do
    it 'evicts pools idle beyond timeout' do
      pool_manager.fetch_or_create('stale') { 'pool_stale' }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      pool_manager.fetch_or_create('fresh') { 'pool_fresh' }

      reaper.start

      sleep 0.2

      expect(disconnect_calls).to(include('stale'))
      expect(pool_manager.tracked?('stale')).to(be(false))
      expect(pool_manager.tracked?('fresh')).to(be(true))
    end
  end

  describe 'max_total eviction' do
    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 999,
        max_total: 2,
        on_evict: on_evict
      )
    end

    it 'evicts LRU pools when over max' do
      3.times do |i|
        pool_manager.fetch_or_create("tenant_#{i}") { "pool_#{i}" }
        pool_manager.instance_variable_get(:@timestamps)["tenant_#{i}"] =
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - (300 - (i * 100))
      end

      reaper.start

      sleep 0.2

      expect(pool_manager.stats[:total_pools]).to(be <= 2)
      expect(disconnect_calls).to(include('tenant_0'))
    end
  end

  # Ties Config's derivation to the admission seam that enforces it. The other
  # derived-budget specs assert the arithmetic (config_spec) or that admission is
  # wired at all (apartment_spec); this one asserts the number actually BOUNDS
  # pool creation -- i.e. that a connection ceiling really is a connection
  # ceiling, which is the whole claim of the max_tenant_connections knob.
  describe 'derived connection-budget enforcement' do
    let(:config) do
      Apartment::Config.new.tap do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.tenant_pool_size = 2
        c.max_tenant_connections = 10 # -> floor(10 / 2) = 5 pools
        c.apply_defaults!
        c.validate!
      end
    end

    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 999, # timer must not race the admission path under test
        idle_timeout: 999,
        max_total: config.effective_pool_budget,
        on_evict: on_evict
      )
    end

    it 'admits at most floor(max_tenant_connections / tenant_pool_size) pools' do
      pool_manager.admission_controller = reaper

      8.times { |i| pool_manager.fetch_or_create("tenant_#{i}") { "pool_#{i}" } }

      expect(config.effective_pool_budget).to(eq(5))
      expect(pool_manager.stats[:total_pools]).to(eq(5))
      # Admission evicted the LRU pools to stay inside the budget, so the
      # tenant-pool connection ceiling holds: 5 pools * tenant_pool_size 2 = 10.
      expect(disconnect_calls).to(include('tenant_0'))
    end
  end

  describe 'pinned pool protection' do
    # A pool Rails' transactional-fixture machinery has pinned to a single
    # connection. Evicting it would strand the fixture transaction.
    def pinned_pool
      pool = Object.new
      pool.instance_variable_set(:@pinned_connection, Object.new)
      pool
    end

    it 'does not evict a pinned pool that is idle beyond timeout' do
      pool_manager.fetch_or_create('pinned') { pinned_pool }
      pool_manager.instance_variable_get(:@timestamps)['pinned'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      pool_manager.fetch_or_create('stale') { 'pool_stale' }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep 0.2

      expect(pool_manager.tracked?('pinned')).to(be(true))
      expect(disconnect_calls).not_to(include('pinned'))
      expect(pool_manager.tracked?('stale')).to(be(false))
    end

    it 'does not evict a pinned pool under max_total LRU pressure' do
      lru_reaper = described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 999,
        max_total: 1,
        on_evict: on_evict
      )

      pool_manager.fetch_or_create('pinned') { pinned_pool }
      pool_manager.instance_variable_get(:@timestamps)['pinned'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 300

      pool_manager.fetch_or_create('evictable') { 'pool_evictable' }
      pool_manager.instance_variable_get(:@timestamps)['evictable'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100

      lru_reaper.start
      sleep 0.2
      lru_reaper.stop

      expect(pool_manager.tracked?('pinned')).to(be(true))
      expect(disconnect_calls).not_to(include('pinned'))
    end
  end

  describe 'in-use pool protection' do
    # A pool with at least one connection currently leased or holding an
    # open transaction — e.g., a long-running migration, a Sidekiq job that
    # opened a transaction, or an unpinned per-example fixture transaction.
    def in_use_pool(leased: true, open_tx: 0)
      pool = Object.new
      conn = Object.new
      conn.define_singleton_method(:in_use?) { leased }
      conn.define_singleton_method(:open_transactions) { open_tx }
      pool.define_singleton_method(:connections) { [conn] }
      pool
    end

    it 'does not evict a pool with a leased connection idle beyond timeout' do
      pool_manager.fetch_or_create('busy') { in_use_pool(leased: true) }
      pool_manager.instance_variable_get(:@timestamps)['busy'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      pool_manager.fetch_or_create('stale') { in_use_pool(leased: false) }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep 0.2

      expect(pool_manager.tracked?('busy')).to(be(true))
      expect(disconnect_calls).not_to(include('busy'))
      expect(pool_manager.tracked?('stale')).to(be(false))
    end

    it 'does not evict a pool with an open transaction (no formal pin)' do
      pool_manager.fetch_or_create('tx_open') { in_use_pool(leased: false, open_tx: 1) }
      pool_manager.instance_variable_get(:@timestamps)['tx_open'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep 0.2

      expect(pool_manager.tracked?('tx_open')).to(be(true))
      expect(disconnect_calls).not_to(include('tx_open'))
    end

    it 'does not evict an in-use pool under max_total LRU pressure' do
      lru_reaper = described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 999,
        max_total: 1,
        on_evict: on_evict
      )

      pool_manager.fetch_or_create('busy') { in_use_pool(leased: true) }
      pool_manager.instance_variable_get(:@timestamps)['busy'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 300

      pool_manager.fetch_or_create('evictable') { in_use_pool(leased: false) }
      pool_manager.instance_variable_get(:@timestamps)['evictable'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100

      lru_reaper.start
      sleep 0.2
      lru_reaper.stop

      expect(pool_manager.tracked?('busy')).to(be(true))
      expect(disconnect_calls).not_to(include('busy'))
    end

    it 'evicts the pool on a later cycle once connections are released' do
      flag = { leased: true }
      live_pool = Object.new
      conn = Object.new
      conn.define_singleton_method(:in_use?) { flag[:leased] }
      conn.define_singleton_method(:open_transactions) { 0 }
      live_pool.define_singleton_method(:connections) { [conn] }

      pool_manager.fetch_or_create('transient') { live_pool }
      pool_manager.instance_variable_get(:@timestamps)['transient'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep 0.15
      expect(pool_manager.tracked?('transient')).to(be(true))

      flag[:leased] = false
      pool_manager.instance_variable_get(:@timestamps)['transient'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      sleep 0.15

      expect(pool_manager.tracked?('transient')).to(be(false))
      expect(disconnect_calls).to(include('transient'))
    end
  end

  describe 'protected tenants' do
    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 1,
        default_tenant: 'public',
        on_evict: on_evict
      )
    end

    it 'never evicts the default tenant' do
      pool_manager.fetch_or_create('public') { 'pool_default' }
      pool_manager.instance_variable_get(:@timestamps)['public'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 9999

      reaper.start

      sleep 0.2

      expect(pool_manager.tracked?('public')).to(be(true))
      expect(disconnect_calls).not_to(include('public'))
    end
  end

  describe 'default tenant composite key guard' do
    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 1,
        default_tenant: 'public',
        on_evict: on_evict
      )
    end

    it 'never evicts pools whose keys start with the default tenant prefix' do
      pool_manager.fetch_or_create('public:writing') { 'pool_pw' }
      pool_manager.fetch_or_create('public:reading') { 'pool_pr' }
      pool_manager.instance_variable_get(:@timestamps)['public:writing'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 9999
      pool_manager.instance_variable_get(:@timestamps)['public:reading'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 9999

      reaper.start

      sleep 0.2

      expect(pool_manager.tracked?('public:writing')).to(be(true))
      expect(pool_manager.tracked?('public:reading')).to(be(true))
      expect(disconnect_calls).not_to(include('public:writing'))
      expect(disconnect_calls).not_to(include('public:reading'))
    end
  end

  describe 'error resilience' do
    let(:bad_callback) { ->(_tenant, _pool) { raise('callback explosion') } }
    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 1,
        on_evict: bad_callback
      )
    end

    it 'continues running when on_evict callback raises' do
      pool_manager.fetch_or_create('tenant_a') { 'pool_a' }
      pool_manager.instance_variable_get(:@timestamps)['tenant_a'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      pool_manager.fetch_or_create('tenant_b') { 'pool_b' }
      pool_manager.instance_variable_get(:@timestamps)['tenant_b'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start

      sleep 0.3

      # Timer should still be running despite callback errors
      expect(reaper).to(be_running)
      # Both tenants should still have been removed from the pool manager
      # (the removal happens before the callback)
      expect(pool_manager.tracked?('tenant_a')).to(be(false))
      expect(pool_manager.tracked?('tenant_b')).to(be(false))
    end
  end

  describe 'instrumentation' do
    it 'emits evict.apartment events on eviction' do
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('evict.apartment') { |event| events << event }

      pool_manager.fetch_or_create('stale') { 'pool_stale' }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start

      sleep(0.2)

      expect(events.any? { |e| e.payload[:tenant] == 'stale' }).to(be(true))
    ensure
      ActiveSupport::Notifications.unsubscribe('evict.apartment')
    end

    it 'emits skip_evict.apartment with reason :pinned when a pinned pool is preserved' do
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('skip_evict.apartment') { |e| events << e }

      pinned = Object.new
      pinned.instance_variable_set(:@pinned_connection, Object.new)
      pool_manager.fetch_or_create('pinned') { pinned }
      pool_manager.instance_variable_get(:@timestamps)['pinned'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep(0.2)

      pinned_skip = events.find { |e| e.payload[:tenant] == 'pinned' }
      expect(pinned_skip).not_to(be_nil)
      expect(pinned_skip.payload).to(include(reason: :pinned, eviction_reason: :idle))
    ensure
      ActiveSupport::Notifications.unsubscribe('skip_evict.apartment')
    end

    it 'emits skip_evict.apartment with reason :in_use including connection state' do
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('skip_evict.apartment') { |e| events << e }

      busy = Object.new
      conn = Object.new
      conn.define_singleton_method(:in_use?) { true }
      conn.define_singleton_method(:open_transactions) { 2 }
      busy.define_singleton_method(:connections) { [conn] }
      pool_manager.fetch_or_create('busy') { busy }
      pool_manager.instance_variable_get(:@timestamps)['busy'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      reaper.start
      sleep(0.2)

      busy_skip = events.find { |e| e.payload[:tenant] == 'busy' }
      expect(busy_skip).not_to(be_nil)
      expect(busy_skip.payload).to(include(reason: :in_use, eviction_reason: :idle,
                                           busy_connections: 1, open_transactions: 2))
    ensure
      ActiveSupport::Notifications.unsubscribe('skip_evict.apartment')
    end

    it 'emits cap_unmet.apartment when protected pools prevent LRU eviction from reaching max_total' do
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

      lru_reaper = described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 999,
        max_total: 1,
        on_evict: on_evict
      )

      pinned = Object.new
      pinned.instance_variable_set(:@pinned_connection, Object.new)
      pool_manager.fetch_or_create('pinned_a') { pinned }
      pool_manager.fetch_or_create('pinned_b') { pinned }
      pool_manager.instance_variable_get(:@timestamps)['pinned_a'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 300
      pool_manager.instance_variable_get(:@timestamps)['pinned_b'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 200

      lru_reaper.start
      sleep(0.2)
      lru_reaper.stop

      cap_event = events.last
      expect(cap_event).not_to(be_nil)
      expect(cap_event.payload).to(include(max_total: 1))
      expect(cap_event.payload[:current]).to(be >= 2)
      expect(cap_event.payload[:unevicted]).to(be_positive)
    ensure
      ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
    end
  end

  describe '#run_cycle' do
    it 'performs one synchronous eviction pass and returns eviction count' do
      pool_manager.fetch_or_create('stale_a') { 'pool_a' }
      pool_manager.fetch_or_create('stale_b') { 'pool_b' }
      pool_manager.instance_variable_get(:@timestamps)['stale_a'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      pool_manager.instance_variable_get(:@timestamps)['stale_b'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      pool_manager.fetch_or_create('fresh') { 'pool_fresh' }

      count = reaper.run_cycle
      expect(count).to(eq(2))
      expect(pool_manager.tracked?('stale_a')).to(be(false))
      expect(pool_manager.tracked?('stale_b')).to(be(false))
      expect(pool_manager.tracked?('fresh')).to(be(true))
    end

    it 'returns 0 when nothing to evict' do
      pool_manager.fetch_or_create('fresh') { 'pool_fresh' }
      count = reaper.run_cycle
      expect(count).to(eq(0))
    end

    it 'does not require the background timer to be running' do
      expect(reaper).not_to(be_running)
      pool_manager.fetch_or_create('stale') { 'pool_stale' }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      count = reaper.run_cycle
      expect(count).to(eq(1))
    end

    it 'respects default_tenant protection' do
      protected_reaper = described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 1,
        default_tenant: 'public',
        on_evict: on_evict
      )
      pool_manager.fetch_or_create('public') { 'pool_default' }
      pool_manager.instance_variable_get(:@timestamps)['public'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 9999
      pool_manager.fetch_or_create('stale') { 'pool_stale' }
      pool_manager.instance_variable_get(:@timestamps)['stale'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10

      count = protected_reaper.run_cycle
      expect(count).to(eq(1))
      expect(pool_manager.tracked?('public')).to(be(true))
      expect(pool_manager.tracked?('stale')).to(be(false))
    end
  end

  describe '#admit! (synchronous admission control)' do
    # A pool with a leased connection — the reaper's in-use guard must protect
    # it from admission eviction just as it protects it from timer eviction.
    def in_use_pool(leased: true, open_tx: 0)
      pool = Object.new
      conn = Object.new
      conn.define_singleton_method(:in_use?) { leased }
      conn.define_singleton_method(:open_transactions) { open_tx }
      pool.define_singleton_method(:connections) { [conn] }
      pool
    end

    def stamp(tenant, seconds_ago)
      pool_manager.instance_variable_get(:@timestamps)[tenant] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - seconds_ago
    end

    let(:reaper) do
      described_class.new(
        pool_manager: pool_manager,
        interval: 0.05,
        idle_timeout: 999,
        max_total: 2,
        default_tenant: 'public',
        on_evict: on_evict
      )
    end

    it 'is a no-op below capacity' do
      pool_manager.fetch_or_create('a') { 'pool_a' }
      reaper.admit!('incoming')
      expect(disconnect_calls).to(be_empty)
      expect(pool_manager.tracked?('a')).to(be(true))
    end

    # #stats materializes the full key array to answer a question #total_pools
    # answers in O(1). Admission asks it on every cold create, so reverting to
    # stats[:total_pools] here is garbage proportional to the pool count.
    it 'reads the pool count without materializing the tenant list' do
      3.times { |i| pool_manager.fetch_or_create("t#{i}") { "p#{i}" } }
      allow(pool_manager).to(receive(:stats).and_call_original)

      reaper.admit!('incoming')

      expect(pool_manager).not_to(have_received(:stats))
    end

    it 'is a no-op when no cap is configured' do
      uncapped = described_class.new(
        pool_manager: pool_manager, interval: 0.05, idle_timeout: 999, on_evict: on_evict
      )
      3.times { |i| pool_manager.fetch_or_create("t#{i}") { "p#{i}" } }
      uncapped.admit!('incoming')
      expect(disconnect_calls).to(be_empty)
    end

    it 'evicts the LRU idle pool to make room when at capacity' do
      pool_manager.fetch_or_create('old') { 'pool_old' }
      stamp('old', 300)
      pool_manager.fetch_or_create('recent') { 'pool_recent' }
      stamp('recent', 10)

      reaper.admit!('incoming')

      expect(disconnect_calls).to(include('old'))
      expect(pool_manager.tracked?('old')).to(be(false))
      expect(pool_manager.tracked?('recent')).to(be(true))
      expect(pool_manager.stats[:total_pools]).to(be < 2)
    end

    # evict fires after the pool is gone. When a raising subscriber propagated,
    # the scan's per-candidate rescue swallowed it after the eviction had
    # happened and moved on to the next candidate, so one admission evicted
    # every idle pool instead of the one it needed (and skipped on_evict).
    it 'evicts only what it needs when an evict subscriber raises' do
      allow(Apartment::Instrumentation).to(receive(:warn))
      ActiveSupport::Notifications.subscribe('evict.apartment') { raise('subscriber blew up') }
      pool_manager.fetch_or_create('old') { 'pool_old' }
      stamp('old', 300)
      pool_manager.fetch_or_create('recent') { 'pool_recent' }
      stamp('recent', 10)

      reaper.admit!('incoming')

      expect(pool_manager.tracked?('recent')).to(be(true))
      expect(pool_manager.tracked?('old')).to(be(false))
      expect(disconnect_calls).to(eq(['old']))
      expect(Apartment::Instrumentation).to(have_received(:warn).with(/evict\.apartment subscriber raised/))
    ensure
      ActiveSupport::Notifications.unsubscribe('evict.apartment')
    end

    it 'drains prior overflow until strictly below the cap' do
      4.times do |i|
        pool_manager.fetch_or_create("t#{i}") { "p#{i}" }
        stamp("t#{i}", 300 - i)
      end
      reaper.admit!('incoming')
      expect(pool_manager.stats[:total_pools]).to(be < 2)
    end

    # Default-tenant pools are skipped before the protection check, so without
    # their own bucket a cap breach caused entirely by them reports
    # `{ pinned: 0, in_use: 0 }` — "nothing was protected" alongside a cap that
    # could not be met, which is the one case where the aggregate misleads
    # rather than merely coarsens.
    it 'tallies default-tenant pools it refuses to consider' do
      pool_manager.fetch_or_create('public') { 'pool_public' }
      pool_manager.fetch_or_create('public:reading') { 'pool_public_reading' }
      stamp('public', 900)
      stamp('public:reading', 800)

      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

      reaper.admit!('incoming')

      expect(events.last.payload[:skipped]).to(eq({ pinned: 0, in_use: 0, default: 2, pending: 0 }))
    ensure
      ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
    end

    it 'never evicts the default tenant to make room' do
      pool_manager.fetch_or_create('public') { 'pool_public' }
      stamp('public', 9999)
      pool_manager.fetch_or_create('evictable') { 'pool_e' }
      stamp('evictable', 100)

      reaper.admit!('incoming')

      expect(pool_manager.tracked?('public')).to(be(true))
      expect(disconnect_calls).not_to(include('public'))
      expect(disconnect_calls).to(include('evictable'))
    end

    context 'when all evictable pools are in use (saturation)' do
      before do
        pool_manager.fetch_or_create('busy_a') { in_use_pool(leased: true) }
        pool_manager.fetch_or_create('busy_b') { in_use_pool(leased: true) }
        stamp('busy_a', 300)
        stamp('busy_b', 200)
      end

      it 'with :evict_idle (default) allows overflow and emits cap_unmet' do
        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        expect { reaper.admit!('incoming') }.not_to(raise_error)
        expect(disconnect_calls).to(be_empty)

        cap_event = events.last
        expect(cap_event).not_to(be_nil)
        expect(cap_event.payload).to(include(max_total: 2))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      # :evict_idle allows the breach; a raising subscriber must not turn the
      # soft cap into a failed admission for the request that hit it.
      it 'with :evict_idle still admits when a cap_unmet subscriber raises' do
        allow(Apartment::Instrumentation).to(receive(:warn))
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { raise('subscriber blew up') }

        expect { reaper.admit!('incoming') }.not_to(raise_error)
        expect(Apartment::Instrumentation).to(have_received(:warn).with(/cap_unmet\.apartment subscriber raised/))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      # The admission scan walks every pool on every cold create. Emitting a
      # per-candidate skip_evict there makes the pass O(n^2) in events: a
      # measured 477-pool breach produced ~218k of them. The aggregate
      # cap_unmet below carries the same fact once per admission.
      it 'emits no per-candidate skip_evict while scanning for a victim' do
        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('skip_evict.apartment') { |e| events << e }

        reaper.admit!('incoming')

        expect(events).to(be_empty)
      ensure
        ActiveSupport::Notifications.unsubscribe('skip_evict.apartment')
      end

      it 'reports why the scan found no victim in the cap_unmet payload' do
        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        reaper.admit!('incoming')

        expect(events.last.payload[:skipped]).to(eq({ pinned: 0, in_use: 2, default: 0, pending: 0 }))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      it 'counts a pinned pool separately from an in-use one' do
        pinned = Object.new
        pinned.instance_variable_set(:@pinned_connection, Object.new)
        pool_manager.fetch_or_create('pinned_c') { pinned }
        stamp('pinned_c', 400)

        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        reaper.admit!('incoming')

        payload = events.last.payload
        expect(payload[:skipped]).to(eq({ pinned: 1, in_use: 2, default: 0, pending: 0 }))
        # The invariant docs/observability.md documents for dashboard authors:
        # every candidate the failed scan saw lands in exactly one bucket, and
        # `current` is read before the incoming pool is inserted, so the three
        # sum to `current` with nothing subtracted for the incoming key. This
        # pins the UNINTERRUPTED scan, which is what the doc claims — a raising
        # candidate is rescued untallied, and the reaper can evict between the
        # scan and the count, so neither is a violation in a live process.
        expect(payload[:skipped].values.sum).to(eq(payload[:current]))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      # in_use covers two different situations: a connection leased to a thread
      # with no transaction open (the fan-out lease leak docs/observability.md
      # describes), and a transaction still open (work in flight, or abandoned
      # mid-transaction). The breakdown separates them beside the tally, so the
      # tally's buckets still sum to current. A transaction counts as
      # open_transaction whether or not its connection is still leased.
      it 'breaks in_use down into leased-only and open-transaction pools' do
        pool_manager.fetch_or_create('tx_leased') { in_use_pool(leased: true, open_tx: 1) }
        pool_manager.fetch_or_create('tx_unleased') { in_use_pool(leased: false, open_tx: 2) }
        stamp('tx_leased', 400)
        stamp('tx_unleased', 500)

        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        reaper.admit!('incoming')

        payload = events.last.payload
        expect(payload[:skipped]).to(eq({ pinned: 0, in_use: 4, default: 0, pending: 0 }))
        expect(payload[:in_use_breakdown]).to(eq({ leased: 2, open_transaction: 2 }))
        expect(payload[:skipped].values.sum).to(eq(payload[:current]))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      # A pool torn down between the protection check and the classification: its
      # connections answer once (leased, so protection_reason says :in_use) and
      # raise after. The per-candidate rescue drops it from the scan, so it must
      # drop out of both tallies. Counting it in skipped[:in_use] before
      # classifying left in_use_breakdown one short of in_use.
      it 'keeps in_use_breakdown summing to in_use when classifying a candidate raises' do
        conn = Object.new
        conn.define_singleton_method(:in_use?) { true }
        conn.define_singleton_method(:open_transactions) { 0 }
        reads = 0
        torn = Object.new
        torn.define_singleton_method(:connections) do
          reads += 1
          raise('pool torn down') if reads > 1

          [conn]
        end
        pool_manager.fetch_or_create('torn_c') { torn }
        stamp('torn_c', 400)

        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }
        allow(reaper).to(receive(:warn))

        reaper.admit!('incoming')

        payload = events.last.payload
        expect(payload[:in_use_breakdown].values.sum).to(eq(payload[:skipped][:in_use]))
        expect(payload[:skipped]).to(eq({ pinned: 0, in_use: 2, default: 0, pending: 0 }))
        expect(reaper).to(have_received(:warn).with(/torn_c.*pool torn down/))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      # Pins the reset. `skipped ||= {}` (accumulating across passes) leaves
      # every other example in this file green, so without this one the
      # semantics are free to drift. Accumulating would count each protected
      # pool once per pass and report in_use: 6 on a process with two busy
      # pools, tripping the leak diagnostic in docs/observability.md.
      it 'reports the final scan only, not the sum over passes' do
        # in-use pools oldest, so every pass walks both before reaching a victim
        pool_manager.fetch_or_create('idle_c') { 'pool_idle_c' }
        pool_manager.fetch_or_create('idle_d') { 'pool_idle_d' }
        stamp('busy_a', 900)
        stamp('busy_b', 800)
        stamp('idle_c', 700)
        stamp('idle_d', 600)

        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        reaper.admit!('incoming')

        expect(events.last.payload[:skipped]).to(eq({ pinned: 0, in_use: 2, default: 0, pending: 0 }))
        expect(events.last.payload[:in_use_breakdown]).to(eq({ leased: 2, open_transaction: 0 }))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      it 'with :raise raises PoolCapacityReached and evicts nothing' do
        raising = described_class.new(
          pool_manager: pool_manager, interval: 0.05, idle_timeout: 999,
          max_total: 2, default_tenant: 'public', overflow_policy: :raise, on_evict: on_evict
        )
        expect { raising.admit!('incoming') }
          .to(raise_error(Apartment::PoolCapacityReached, /capacity/))
        expect(disconnect_calls).to(be_empty)
      end
    end

    # A pool another thread has just built and not yet leased from has no
    # connection, so neither :pinned nor :in_use applied, and when every older
    # pool was busy the scan took it. That thread's first checkout then raised
    # ConnectionNotEstablished, or lost its connection mid-connect (#530).
    context 'when the only other candidate was just built and has no connection yet' do
      def pool_with(*conns)
        pool = Object.new
        pool.define_singleton_method(:connections) { conns }
        pool
      end

      def age_insert(tenant, seconds)
        pool_manager.instance_variable_get(:@created_at)[tenant] =
          [pool_manager.peek(tenant), Process.clock_gettime(Process::CLOCK_MONOTONIC) - seconds]
      end

      before do
        pool_manager.fetch_or_create('busy') { in_use_pool(leased: true) }
        stamp('busy', 300)
      end

      it 'does not evict it' do
        pool_manager.fetch_or_create('fresh') { pool_with }

        reaper.admit!('incoming')

        expect(pool_manager.tracked?('fresh')).to(be(true))
        expect(disconnect_calls).to(be_empty)
      end

      it 'tallies it as pending on cap_unmet' do
        pool_manager.fetch_or_create('fresh') { pool_with }
        events = Concurrent::Array.new
        ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |e| events << e }

        reaper.admit!('incoming')

        payload = events.last.payload
        expect(payload[:skipped]).to(eq({ pinned: 0, in_use: 1, default: 0, pending: 1 }))
        expect(payload[:skipped].values.sum).to(eq(payload[:current]))
      ensure
        ActiveSupport::Notifications.unsubscribe('cap_unmet.apartment')
      end

      it 'evicts it once it is older than the grace window' do
        pool_manager.fetch_or_create('fresh') { pool_with }
        age_insert('fresh', described_class::FIRST_CHECKOUT_GRACE + 1)

        reaper.admit!('incoming')

        expect(disconnect_calls).to(eq(['fresh']))
      end

      # Pending means "no connection yet", not "new": once the first checkout has
      # come and gone, an idle pool is an ordinary eviction candidate.
      it 'evicts a pool just built whose connection is already checked in' do
        idle_conn = Object.new
        idle_conn.define_singleton_method(:in_use?) { false }
        idle_conn.define_singleton_method(:open_transactions) { 0 }
        pool_manager.fetch_or_create('fresh') { pool_with(idle_conn) }

        reaper.admit!('incoming')

        expect(disconnect_calls).to(eq(['fresh']))
      end

      # The first connection is adopted and leased between two reads of the
      # pool: the first read sees none, every later one sees it leased. Read
      # in_use-then-pending, both guards answered no and the pool was evicted
      # mid-checkout. Pending reads first, so whichever read sees the lease is
      # the in_use one.
      it 'protects a pool whose first connection arrives between the protection reads' do
        leased = Object.new
        leased.define_singleton_method(:in_use?) { true }
        leased.define_singleton_method(:open_transactions) { 0 }
        reads = 0
        arriving = Object.new
        arriving.define_singleton_method(:connections) { (reads += 1) == 1 ? [] : [leased] }
        pool_manager.fetch_or_create('arriving') { arriving }

        reaper.admit!('incoming')

        expect(pool_manager.tracked?('arriving')).to(be(true))
      end

      it 'with :raise raises PoolCapacityReached rather than evict it' do
        raising = described_class.new(
          pool_manager: pool_manager, interval: 0.05, idle_timeout: 999,
          max_total: 2, default_tenant: 'public', overflow_policy: :raise, on_evict: on_evict
        )
        pool_manager.fetch_or_create('fresh') { pool_with }

        expect { raising.admit!('incoming') }.to(raise_error(Apartment::PoolCapacityReached))
        expect(pool_manager.tracked?('fresh')).to(be(true))
      end
    end
  end

  describe 'pending pool protection on the timer path' do
    it 'skips a pool just built with no connection on the idle pass' do
      fresh = Object.new
      fresh.define_singleton_method(:connections) { [] }
      pool_manager.fetch_or_create('fresh') { fresh }
      pool_manager.instance_variable_get(:@timestamps)['fresh'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('skip_evict.apartment') { |e| events << e }

      reaper.run_cycle

      expect(pool_manager.tracked?('fresh')).to(be(true))
      expect(events.map { |e| e.payload.slice(:reason, :eviction_reason) })
        .to(eq([{ reason: :pending, eviction_reason: :idle }]))
    ensure
      ActiveSupport::Notifications.unsubscribe('skip_evict.apartment')
    end

    it 'skips a pool just built with no connection and reports it as pending' do
      lru_reaper = described_class.new(
        pool_manager: pool_manager, interval: 0.05, idle_timeout: 999, max_total: 1, on_evict: on_evict
      )
      fresh = Object.new
      fresh.define_singleton_method(:connections) { [] }
      pool_manager.fetch_or_create('fresh') { fresh }
      pool_manager.fetch_or_create('older') { 'pool_older' }
      # fresh is least recently used, so an unprotected LRU pass takes it first
      pool_manager.instance_variable_get(:@timestamps)['fresh'] =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) - 100
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('skip_evict.apartment') { |e| events << e }

      lru_reaper.run_cycle

      expect(pool_manager.tracked?('fresh')).to(be(true))
      expect(disconnect_calls).to(eq(['older']))
      expect(events.map { |e| e.payload.slice(:tenant, :reason, :eviction_reason) })
        .to(eq([{ tenant: 'fresh', reason: :pending, eviction_reason: :lru }]))
    ensure
      ActiveSupport::Notifications.unsubscribe('skip_evict.apartment')
    end
  end

  describe 'eviction race (timer vs admission target the same tenant)' do
    it 'fires no :evict event and no on_evict when the pool was already removed' do
      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('evict.apartment') { |e| events << e }

      # 'ghost' is absent from the manager — a racing evictor already removed it.
      result = reaper.send(:evict_tenant, 'ghost', reason: :idle)

      expect(result).to(be_nil)
      expect(disconnect_calls).not_to(include('ghost'))
      expect(events.any? { |e| e.payload[:tenant] == 'ghost' }).to(be(false))
    ensure
      ActiveSupport::Notifications.unsubscribe('evict.apartment')
    end
  end
end
