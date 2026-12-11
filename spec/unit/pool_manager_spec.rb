# frozen_string_literal: true

require 'spec_helper'

RSpec.describe(Apartment::PoolManager) do
  subject(:manager) { described_class.new }

  describe '#fetch_or_create' do
    it 'creates and caches a new entry' do
      result = manager.fetch_or_create('tenant_a') { 'pool_a' }
      expect(result).to(eq('pool_a'))
    end

    it 'returns cached entry on subsequent calls' do
      call_count = 0
      2.times do
        manager.fetch_or_create('tenant_a') do
          call_count += 1
          "pool_#{call_count}"
        end
      end
      expect(manager.fetch_or_create('tenant_a') { 'new' }).to(eq('pool_1'))
    end

    it 'tracks seconds_idle for the pool' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      stats = manager.stats_for('tenant_a')
      expect(stats[:seconds_idle]).to(be_within(1).of(0))
    end
  end

  describe '#fetch_or_create when block raises' do
    it 'does not store a value and re-raises' do
      expect { manager.fetch_or_create('bad') { raise('pool creation failed') } }
        .to(raise_error(RuntimeError, 'pool creation failed'))
      expect(manager.tracked?('bad')).to(be(false))
    end
  end

  describe '#fetch_or_create with an admission controller' do
    # A fake admission controller that records the keys it was asked to admit
    # and can be told to evict a specific tenant inline (mirroring the reaper).
    def controller(&admit)
      admit ||= ->(_key) {}
      ctrl = Object.new
      ctrl.define_singleton_method(:admit!, &admit)
      ctrl
    end

    it 'calls admit! before building a pool on the cold path' do
      seen = []
      manager.admission_controller = controller { |key| seen << key }

      manager.fetch_or_create('acme') { 'pool_acme' }
      expect(seen).to(eq(['acme']))
    end

    it 'does not call admit! when reusing an existing pool (hot path)' do
      manager.fetch_or_create('acme') { 'pool_acme' }
      seen = []
      manager.admission_controller = controller { |key| seen << key }

      result = manager.fetch_or_create('acme') { 'should_not_build' }
      expect(result).to(eq('pool_acme'))
      expect(seen).to(be_empty)
    end

    it 'evicts inline so the count stays within cap across a cold fan-out' do
      # admit! removes the LRU pool whenever two are already tracked, capping at 2.
      mgr = manager
      manager.admission_controller = controller do |_key|
        mgr.remove(mgr.lru_tenants(count: 1).first) if mgr.stats[:total_pools] >= 2
      end

      5.times { |i| manager.fetch_or_create("t#{i}") { "p#{i}" } }
      expect(manager.stats[:total_pools]).to(be <= 2)
    end

    it 'does not store a pool and re-raises when the block raises under admission' do
      manager.admission_controller = controller
      expect { manager.fetch_or_create('bad') { raise('boom') } }
        .to(raise_error(RuntimeError, 'boom'))
      expect(manager.tracked?('bad')).to(be(false))
    end

    it 'propagates an admit! raise without building the pool' do
      manager.admission_controller = controller { |_key| raise(Apartment::PoolCapacityReached.new(max_total: 1)) }
      expect { manager.fetch_or_create('acme') { 'pool_acme' } }
        .to(raise_error(Apartment::PoolCapacityReached))
      expect(manager.tracked?('acme')).to(be(false))
    end
  end

  # create.apartment is tenant creation (Tenant.create), so nothing counted pool
  # creation: churn could only be inferred from evict.apartment.
  describe 'pool_create.apartment' do
    let(:events) { Concurrent::Array.new }
    let!(:subscriber) do
      ActiveSupport::Notifications.subscribe('pool_create.apartment') do |*, payload|
        events << { tenant: payload[:tenant], tracked: manager.tracked?(payload[:tenant]) }
      end
    end

    after { ActiveSupport::Notifications.unsubscribe(subscriber) }

    def admit_everything(mgr)
      controller = Object.new
      controller.define_singleton_method(:admit!) { |_key| nil }
      mgr.admission_controller = controller
    end

    shared_examples 'a pool-create event' do
      it 'fires once per cold create, after the pool is tracked, carrying the pool key' do
        manager.fetch_or_create('acme:writing') { 'pool' }
        manager.fetch_or_create('acme:writing') { 'unused' }

        expect(events).to(eq([{ tenant: 'acme:writing', tracked: true }]))
      end

      it 'does not fire when the block raises' do
        expect { manager.fetch_or_create('bad') { raise('boom') } }.to(raise_error('boom'))
        expect(events).to(be_empty)
      end

      # The pool is built and tracked by the time the event fires, so a raise
      # there could not undo the create; it would only fail the caller's first
      # query in the tenant. The error is warned instead.
      it 'returns the tracked pool when a subscriber raises' do
        allow(Apartment::Instrumentation).to(receive(:warn))
        raising = ActiveSupport::Notifications.subscribe('pool_create.apartment') { raise('subscriber blew up') }

        expect(manager.fetch_or_create('acme:writing') { 'pool' }).to(eq('pool'))
        expect(manager.tracked?('acme:writing')).to(be(true))
        expect(Apartment::Instrumentation).to(have_received(:warn).with(/pool_create\.apartment subscriber raised/))
      ensure
        ActiveSupport::Notifications.unsubscribe(raising)
      end

      # Fired outside the creation lock (the map's write lock uncapped,
      # @create_mutex capped): a subscriber that resolves another pool would
      # otherwise raise ThreadError on a recursive lock, and a slow one would
      # stall every other creator in the process. Resolving a pool there is
      # still unsupported under a cap (see instrument_pool_create); this only
      # pins the lock placement.
      it 'fires outside the creation lock, so a nested create does not hit a recursive lock' do
        mgr = manager
        nested = ActiveSupport::Notifications.subscribe('pool_create.apartment') do |*, payload|
          mgr.fetch_or_create('beta:writing') { 'pool_beta' } if payload[:tenant] == 'acme:writing'
        end

        manager.fetch_or_create('acme:writing') { 'pool' }

        expect(manager.tracked?('beta:writing')).to(be(true))
      ensure
        ActiveSupport::Notifications.unsubscribe(nested)
      end
    end

    context 'without an admission controller' do
      it_behaves_like 'a pool-create event'
    end

    context 'with an admission controller' do
      before { admit_everything(manager) }

      it_behaves_like 'a pool-create event'

      it 'does not fire when admission refuses the pool' do
        manager.admission_controller = Object.new.tap do |c|
          c.define_singleton_method(:admit!) { |_key| raise(Apartment::PoolCapacityReached.new(max_total: 1)) }
        end

        expect { manager.fetch_or_create('acme:writing') { 'pool' } }.to(raise_error(Apartment::PoolCapacityReached))
        expect(events).to(be_empty)
      end
    end
  end

  describe '#get' do
    it 'returns the pool for an existing tenant' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      expect(manager.get('tenant_a')).to(eq('pool_a'))
    end

    it 'returns nil for unknown tenants' do
      expect(manager.get('unknown')).to(be_nil)
    end

    it 'resets seconds_idle on access' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      manager.instance_variable_get(:@timestamps)['tenant_a'] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 600
      manager.get('tenant_a')
      expect(manager.stats_for('tenant_a')[:seconds_idle]).to(be_within(1).of(0))
    end

    it 'does not create timestamps for unknown tenants' do
      manager.get('unknown')
      expect(manager.stats_for('unknown')).to(be_nil)
    end
  end

  describe '#peek' do
    it 'returns the pool for an existing tenant' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      expect(manager.peek('tenant_a')).to(eq('pool_a'))
    end

    it 'returns nil for unknown tenants' do
      expect(manager.peek('unknown')).to(be_nil)
    end

    it 'does not reset seconds_idle on access' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      manager.instance_variable_get(:@timestamps)['tenant_a'] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 600
      manager.peek('tenant_a')
      expect(manager.stats_for('tenant_a')[:seconds_idle]).to(be_within(1).of(600))
    end
  end

  # The insert time PoolReaper reads to protect a pool between its insert and its
  # first checkout (#530). It must be separate from the last-use timestamp: a
  # pool that is reused but never checked out would otherwise stay "new" forever.
  describe '#created_within?' do
    def age_insert(tenant_key, seconds)
      manager.instance_variable_get(:@created_at)[tenant_key] =
        [manager.peek(tenant_key), Process.clock_gettime(Process::CLOCK_MONOTONIC) - seconds]
    end

    it 'is true for a pool just built, with or without an admission controller' do
      manager.fetch_or_create('uncapped') { 'pool_u' }
      manager.admission_controller = Object.new.tap { |c| c.define_singleton_method(:admit!) { |_key| nil } }
      manager.fetch_or_create('capped') { 'pool_c' }

      expect(manager.created_within?('uncapped', 5)).to(be(true))
      expect(manager.created_within?('capped', 5)).to(be(true))
    end

    it 'is not refreshed by reuse' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      age_insert('tenant_a', 10)

      manager.get('tenant_a')
      manager.fetch_or_create('tenant_a') { 'unused' }

      expect(manager.created_within?('tenant_a', 5)).to(be(false))
    end

    it 'is false for an unknown tenant' do
      expect(manager.created_within?('unknown', 5)).to(be(false))
    end

    it 'forgets a removed pool' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      manager.remove('tenant_a')

      expect(manager.created_within?('tenant_a', 5)).to(be(false))
    end

    # The reaper's timer path removes pools without the creation lock, so a
    # replacement can be built between remove's pool delete and its insert-time
    # delete. Remove forgets the insert time of the pool it removed, not the
    # replacement's.
    it "keeps a replacement's insert time when the pool it replaced is removed" do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      pools = manager.instance_variable_get(:@pools)
      allow(pools).to(receive(:delete).and_wrap_original do |original, key|
        original.call(key).tap { manager.fetch_or_create(key) { 'pool_a2' } }
      end)

      manager.remove('tenant_a')

      expect(manager.peek('tenant_a')).to(eq('pool_a2'))
      expect(manager.created_within?('tenant_a', 5)).to(be(true))
    end

    it 'starts over when a removed pool is built again' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      age_insert('tenant_a', 10)
      manager.remove('tenant_a')

      manager.fetch_or_create('tenant_a') { 'pool_a2' }
      expect(manager.created_within?('tenant_a', 5)).to(be(true))
    end
  end

  describe '#remove' do
    it 'removes a tracked pool' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      manager.remove('tenant_a')
      expect(manager.tracked?('tenant_a')).to(be(false))
    end

    it 'returns the removed value' do
      manager.fetch_or_create('tenant_a') { 'pool_a' }
      expect(manager.remove('tenant_a')).to(eq('pool_a'))
    end

    it 'returns nil for unknown tenants' do
      expect(manager.remove('unknown')).to(be_nil)
    end
  end

  describe '#idle_tenants' do
    it 'returns tenants idle beyond threshold' do
      manager.fetch_or_create('old') { 'pool_old' }
      manager.instance_variable_get(:@timestamps)['old'] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 600
      manager.fetch_or_create('recent') { 'pool_recent' }

      idle = manager.idle_tenants(timeout: 300)
      expect(idle).to(include('old'))
      expect(idle).not_to(include('recent'))
    end
  end

  describe '#lru_tenants' do
    it 'returns tenants sorted by least recently accessed' do
      manager.fetch_or_create('a') { 'pool_a' }
      manager.instance_variable_get(:@timestamps)['a'] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 300
      manager.fetch_or_create('b') { 'pool_b' }
      manager.instance_variable_get(:@timestamps)['b'] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 200
      manager.fetch_or_create('c') { 'pool_c' }

      lru = manager.lru_tenants(count: 2)
      expect(lru).to(eq(%w[a b]))
    end
  end

  describe '#stats' do
    it 'returns pool count and tenant list' do
      manager.fetch_or_create('a') { 'pool_a' }
      manager.fetch_or_create('b') { 'pool_b' }

      stats = manager.stats
      expect(stats[:total_pools]).to(eq(2))
      expect(stats[:tenants]).to(contain_exactly('a', 'b'))
    end
  end

  describe '#total_pools' do
    it 'returns the pool count' do
      manager.fetch_or_create('a') { 'pool_a' }
      manager.fetch_or_create('b') { 'pool_b' }

      expect(manager.total_pools).to(eq(2))
    end
  end

  describe '#clear' do
    it 'removes all tracked pools' do
      manager.fetch_or_create('a') { 'pool_a' }
      manager.fetch_or_create('b') { 'pool_b' }
      manager.clear
      expect(manager.stats[:total_pools]).to(eq(0))
    end
  end

  describe '#remove_tenant' do
    it 'removes all pools for the given tenant prefix' do
      manager.fetch_or_create('acme:writing') { 'pool_aw' }
      manager.fetch_or_create('acme:reading') { 'pool_ar' }
      manager.fetch_or_create('other:writing') { 'pool_ow' }

      removed = manager.remove_tenant('acme')

      expect(removed.map(&:first)).to(contain_exactly('acme:writing', 'acme:reading'))
      expect(manager.tracked?('acme:writing')).to(be(false))
      expect(manager.tracked?('acme:reading')).to(be(false))
      expect(manager.tracked?('other:writing')).to(be(true))
    end

    it 'returns empty array when no pools match' do
      manager.fetch_or_create('other:writing') { 'pool_ow' }
      expect(manager.remove_tenant('acme')).to(eq([]))
    end
  end

  describe '#evict_by_role' do
    it 'removes all pools with the given role suffix' do
      manager.fetch_or_create('acme:writing') { 'pool_aw' }
      manager.fetch_or_create('acme:db_manager') { 'pool_am' }
      manager.fetch_or_create('other:db_manager') { 'pool_om' }
      manager.fetch_or_create('other:writing') { 'pool_ow' }

      removed = manager.evict_by_role(:db_manager)

      expect(removed.map(&:first)).to(contain_exactly('acme:db_manager', 'other:db_manager'))
      expect(manager.tracked?('acme:db_manager')).to(be(false))
      expect(manager.tracked?('other:db_manager')).to(be(false))
      expect(manager.tracked?('acme:writing')).to(be(true))
      expect(manager.tracked?('other:writing')).to(be(true))
    end

    it 'returns empty array when no pools match' do
      manager.fetch_or_create('acme:writing') { 'pool_aw' }
      expect(manager.evict_by_role(:db_manager)).to(eq([]))
    end
  end

  describe 'thread safety' do
    it 'handles concurrent fetch_or_create without duplicates' do
      results = Concurrent::Array.new
      threads = Array.new(10) do
        Thread.new { results << manager.fetch_or_create('shared') { SecureRandom.hex } }
      end
      threads.each(&:join)

      expect(results.uniq.size).to(eq(1))
    end
  end
end
