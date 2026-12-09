# frozen_string_literal: true

require 'spec_helper'
require_relative '../../lib/apartment/migrator'

RSpec.describe(Apartment::Migrator::Result) do
  subject(:result) do
    described_class.new(
      tenant: 'acme',
      status: :success,
      duration: 1.23,
      error: nil,
      versions_run: [20_260_401_000_000, 20_260_402_000_000]
    )
  end

  it 'is frozen (Data.define)' do
    expect(result).to(be_frozen)
  end

  it 'exposes all attributes' do
    expect(result.tenant).to(eq('acme'))
    expect(result.status).to(eq(:success))
    expect(result.duration).to(eq(1.23))
    expect(result.error).to(be_nil)
    expect(result.versions_run).to(eq([20_260_401_000_000, 20_260_402_000_000]))
  end
end

RSpec.describe(Apartment::Migrator::MigrationRun) do
  let(:success_result) do
    Apartment::Migrator::Result.new(
      tenant: 'acme', status: :success, duration: 1.0, error: nil, versions_run: [1]
    )
  end
  let(:failed_result) do
    Apartment::Migrator::Result.new(
      tenant: 'broken', status: :failed, duration: 0.5,
      error: StandardError.new('boom'), versions_run: []
    )
  end
  let(:skipped_result) do
    Apartment::Migrator::Result.new(
      tenant: 'current', status: :skipped, duration: 0.01, error: nil, versions_run: []
    )
  end

  describe 'with mixed results' do
    subject(:run) do
      described_class.new(
        results: [success_result, failed_result, skipped_result],
        total_duration: 2.5,
        threads: 4
      )
    end

    describe '#succeeded' do
      it 'returns only success results' do
        expect(run.succeeded.map(&:tenant)).to(eq(['acme']))
      end
    end

    describe '#failed' do
      it 'returns only failed results' do
        expect(run.failed.map(&:tenant)).to(eq(['broken']))
      end
    end

    describe '#skipped' do
      it 'returns only skipped results' do
        expect(run.skipped.map(&:tenant)).to(eq(['current']))
      end
    end

    describe '#success?' do
      it 'returns false when there are failures' do
        expect(run.success?).to(be(false))
      end
    end

    describe '#summary' do
      it 'includes counts, timing, and error details' do
        summary = run.summary
        expect(summary).to(include('3 tenants'))
        expect(summary).to(include('2.5s'))
        expect(summary).to(include('1 succeeded'))
        expect(summary).to(include('1 failed'))
        expect(summary).to(include('1 skipped'))
        expect(summary).to(include('broken'))
        expect(summary).to(include('StandardError'))
        expect(summary).to(include('boom'))
      end
    end
  end

  describe 'with all success' do
    subject(:run) do
      described_class.new(
        results: [success_result, skipped_result],
        total_duration: 1.0,
        threads: 2
      )
    end

    it '#success? returns true' do
      expect(run.success?).to(be(true))
    end

    it '#summary omits failed section' do
      summary = run.summary
      expect(summary).to(include('2 tenants'))
      expect(summary).to(include('1 succeeded'))
      expect(summary).to(include('1 skipped'))
      expect(summary).not_to(include('failed'))
    end
  end
end

RSpec.describe(Apartment::Migrator) do
  # The real lock opens its own database connection; spec/unit/migration_lock_spec.rb
  # covers it, and the integration specs run it against PostgreSQL and MySQL.
  let(:pass_lock) { instance_double(Apartment::MigrationLock, acquire!: nil, release: nil) }

  before do
    Apartment.configure do |c|
      c.tenant_strategy = :schema
      c.tenants_provider = -> { %w[acme beta] }
      c.default_tenant = 'public'
    end
    allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(:primary_db_config))
    allow(Apartment::MigrationLock).to(receive(:new).and_return(pass_lock))
  end

  describe '#initialize' do
    it 'defaults to 0 threads and nil version' do
      migrator = described_class.new
      expect(migrator.instance_variable_get(:@threads)).to(eq(0))
      expect(migrator.instance_variable_get(:@version)).to(be_nil)
    end

    it 'accepts threads and version parameters' do
      migrator = described_class.new(threads: 8, version: 20_260_401_000_000)
      expect(migrator.instance_variable_get(:@threads)).to(eq(8))
      expect(migrator.instance_variable_get(:@version)).to(eq(20_260_401_000_000))
    end
  end

  describe '#run' do
    let(:migrator) { described_class.new(threads: 0) }
    let(:mock_migration_context) { instance_double('ActiveRecord::MigrationContext') }
    let(:mock_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool') }
    let(:mock_connection) { double('connection') }

    before do
      allow(ActiveRecord::Base).to(receive_messages(connection_pool: mock_pool, lease_connection: mock_connection))
      allow(mock_connection).to(receive(:instance_variable_get).and_return(true))
      allow(mock_connection).to(receive(:instance_variable_set))
      allow(mock_connection).to(receive(:instance_variable_defined?)
        .with(:@advisory_locks_enabled).and_return(true))
      allow(mock_pool).to(receive(:migration_context).and_return(mock_migration_context))
      allow(mock_pool).to(receive(:release_connection))
      allow(mock_pool).to(receive(:lease_connection))
      allow(mock_migration_context).to(receive_messages(needs_migration?: true, migrate: []))
      allow(Apartment::Instrumentation).to(receive(:instrument))
      allow(Apartment::Tenant).to(receive(:switch)) { |_tenant, &block| block.call }
    end

    it 'returns a MigrationRun' do
      result = migrator.run
      expect(result).to(be_a(Apartment::Migrator::MigrationRun))
    end

    it 'includes primary and tenant results' do
      result = migrator.run
      tenants = result.results.map(&:tenant)
      expect(tenants).to(include('public'))
      expect(tenants).to(include('acme'))
      expect(tenants).to(include('beta'))
    end

    it 'primary result comes first' do
      result = migrator.run
      expect(result.results.first.tenant).to(eq('public'))
    end

    it 'returns :skipped for tenants with no pending migrations' do
      allow(mock_migration_context).to(receive(:needs_migration?).and_return(false))
      result = migrator.run
      expect(result.results.map(&:status)).to(all(eq(:skipped)))
    end

    it 'captures errors without halting the run when a tenant fails' do
      call_count = 0
      allow(mock_migration_context).to(receive(:migrate)) do
        call_count += 1
        raise(StandardError, 'boom') if call_count == 2

        []
      end
      result = migrator.run
      expect(result.failed.size).to(be >= 1)
      expect(result.results.size).to(eq(3))
    end

    it 'aborts and returns only the primary result when primary migration fails' do
      allow(mock_migration_context).to(receive(:migrate).and_raise(StandardError, 'db down'))
      result = migrator.run
      expect(result.results.size).to(eq(1))
      expect(result.results.first.status).to(eq(:failed))
      expect(result).not_to(be_success)
    end

    it 'instruments each migration' do
      expect(Apartment::Instrumentation).to(receive(:instrument)
        .with(:migrate_tenant, hash_including(:tenant)).at_least(3).times)
      migrator.run
    end

    it 'switches tenant for each tenant migration' do
      migrator.run
      expect(Apartment::Tenant).to(have_received(:switch).with('acme'))
      expect(Apartment::Tenant).to(have_received(:switch).with('beta'))
    end

    it 'disables advisory locks for tenant migrations and restores afterward' do
      migrator.run
      expect(mock_connection).to(have_received(:instance_variable_set)
        .with(:@advisory_locks_enabled, false).at_least(:twice))
      expect(mock_connection).to(have_received(:instance_variable_set)
        .with(:@advisory_locks_enabled, true).at_least(:twice))
    end

    it 'warns and still runs migrations when the connection lacks the advisory-lock ivar' do
      allow(mock_connection).to(receive(:instance_variable_defined?)
        .with(:@advisory_locks_enabled).and_return(false))
      expect(migrator).to(receive(:warn).with(/cannot disable advisory locks/i).at_least(:once))
      result = migrator.run
      expect(result).to(be_a(Apartment::Migrator::MigrationRun))
    end

    it 'handles empty tenant list' do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.default_tenant = 'public'
      end
      result = migrator.run
      expect(result.results.size).to(eq(1))
    end

    context 'with target version' do
      let(:migrator) { described_class.new(threads: 0, version: 20_260_401_000_000) }

      it 'passes version to migrate' do
        expect(mock_migration_context).to(receive(:migrate).with(20_260_401_000_000).at_least(:once).and_return([]))
        migrator.run
      end

      it 'does not skip based on needs_migration? when version is set' do
        allow(mock_migration_context).to(receive(:needs_migration?).and_return(false))
        result = migrator.run
        # With a version target, migrate is called even if needs_migration? is false
        # (could be a rollback to an older version)
        expect(result.results.map(&:status)).to(all(eq(:success)))
      end
    end

    describe 'pass lock' do
      def contended = ActiveRecord::ConcurrentMigrationError.new('another Apartment migration pass')

      it 'builds the lock from the primary config, captured before any tenant switch' do
        migrator.run
        expect(Apartment::MigrationLock).to(have_received(:new).with(:primary_db_config))
      end

      # Under database-per-tenant a tenant's config names the tenant's database, so a
      # lock built from it would not exclude a pass holding the primary's.
      it 'builds the lock from the primary config when called inside a tenant' do
        allow(ActiveRecord::Base).to(receive(:connection_db_config)) do
          Apartment::Current.tenant ? :tenant_db_config : :primary_db_config
        end
        Apartment::Current.set(tenant: 'acme') { migrator.run }
        expect(Apartment::MigrationLock).to(have_received(:new).with(:primary_db_config))
      end

      it 'takes no lock when nothing is pending, so concurrent no-op passes never contend' do
        allow(mock_migration_context).to(receive(:needs_migration?).and_return(false))
        migrator.run
        expect(pass_lock).not_to(have_received(:acquire!))
      end

      it 'takes the lock before migrating a context with pending work' do
        expect(pass_lock).to(receive(:acquire!).ordered)
        expect(mock_migration_context).to(receive(:migrate).ordered.and_return([]))
        allow(mock_migration_context).to(receive(:migrate).and_return([]))
        migrator.run
      end

      it 'checks tenants for pending work even when the primary is up to date' do
        allow(mock_migration_context).to(receive(:needs_migration?).and_return(false, true, false))
        migrator.run
        expect(pass_lock).to(have_received(:acquire!).once)
      end

      it 'fails a pending tenant without migrating it when another pass holds the lock' do
        allow(mock_migration_context).to(receive(:needs_migration?).and_return(false, true, false))
        allow(pass_lock).to(receive(:acquire!).and_raise(contended))
        result = migrator.run

        expect(result.failed.map(&:tenant)).to(eq(['acme']))
        expect(result.failed.first.error).to(be_a(ActiveRecord::ConcurrentMigrationError))
        expect(result.skipped.map(&:tenant)).to(eq(%w[public beta]))
        expect(mock_migration_context).not_to(have_received(:migrate))
      end

      it 'fails the primary and stops when another pass holds the lock' do
        allow(pass_lock).to(receive(:acquire!).and_raise(contended))
        result = migrator.run

        expect(result.results.map(&:tenant)).to(eq(['public']))
        expect(result.failed.first.error).to(be_a(ActiveRecord::ConcurrentMigrationError))
        expect(mock_migration_context).not_to(have_received(:migrate))
      end

      it 'releases the lock at the end of the pass' do
        migrator.run
        expect(pass_lock).to(have_received(:release))
      end

      it 'releases the lock when the pass raises' do
        Apartment.configure do |c|
          c.tenant_strategy = :schema
          c.tenants_provider = -> { raise('provider down') }
          c.default_tenant = 'public'
        end
        expect { migrator.run }.to(raise_error('provider down'))
        expect(pass_lock).to(have_received(:release))
      end
    end
  end

  describe 'failure instrumentation' do
    # The success path instruments :migrate_tenant; failures must be symmetric so
    # an adopter can subscribe to them and route the structured error (tenant +
    # exception) to their error tracker, instead of it being stranded on stdout.
    # These use real ActiveSupport::Notifications (no Instrumentation stub) and
    # also assert the Migrator's non-raising return contract is unchanged.
    let(:mock_migration_context) { instance_double('ActiveRecord::MigrationContext') }
    let(:mock_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool') }
    let(:mock_connection) { double('connection') }

    before do
      allow(ActiveRecord::Base).to(receive_messages(connection_pool: mock_pool, lease_connection: mock_connection))
      allow(mock_connection).to(receive(:instance_variable_get).and_return(true))
      allow(mock_connection).to(receive(:instance_variable_set))
      allow(mock_connection).to(receive(:instance_variable_defined?)
        .with(:@advisory_locks_enabled).and_return(true))
      allow(mock_pool).to(receive(:migration_context).and_return(mock_migration_context))
      allow(mock_pool).to(receive(:release_connection))
      allow(mock_pool).to(receive(:lease_connection))
      allow(mock_migration_context).to(receive(:needs_migration?).and_return(true))
      allow(Apartment::Tenant).to(receive(:switch)) { |_tenant, &block| block.call }
    end

    it 'emits migrate_tenant_failed.apartment with tenant, error, and duration when a tenant migration fails' do
      boom = StandardError.new('boom')
      allow(mock_migration_context).to(receive(:migrate).and_raise(boom))

      events = []
      ActiveSupport::Notifications.subscribe('migrate_tenant_failed.apartment') { |e| events << e }

      described_class.new(threads: 0).send(:migrate_tenant, 'acme')

      expect(events.size).to(eq(1))
      payload = events.first.payload
      expect(payload[:tenant]).to(eq('acme'))
      expect(payload[:error]).to(be(boom))
      expect(payload[:duration]).to(be_a(Numeric))
    ensure
      ActiveSupport::Notifications.unsubscribe('migrate_tenant_failed.apartment')
    end

    it 'still returns a failed Result and surfaces in MigrationRun#failed (contract unchanged)' do
      call_count = 0
      allow(mock_migration_context).to(receive(:migrate)) do
        call_count += 1
        raise(StandardError, 'boom') if call_count == 2

        []
      end

      failed_events = []
      ActiveSupport::Notifications.subscribe('migrate_tenant_failed.apartment') { |e| failed_events << e }

      run = described_class.new(threads: 0).run

      expect(run.failed.size).to(eq(1))
      expect(run.results.size).to(eq(3))
      expect(failed_events.map { |e| e.payload[:tenant] }).to(eq(run.failed.map(&:tenant)))
    ensure
      ActiveSupport::Notifications.unsubscribe('migrate_tenant_failed.apartment')
    end

    it 'does not let a raising subscriber break the non-raising contract' do
      # ActiveSupport::Notifications propagates subscriber exceptions through
      # instrument, and the failure event fires inside migrate_tenant's rescue
      # block. Without isolation, a raising subscriber would turn a captured
      # per-tenant failure into an unhandled raise out of the Migrator.
      allow(mock_migration_context).to(receive(:migrate).and_raise(StandardError, 'boom'))
      ActiveSupport::Notifications.subscribe('migrate_tenant_failed.apartment') { raise('subscriber blew up') }

      migrator = described_class.new(threads: 0)
      allow(Apartment::Instrumentation).to(receive(:warn))

      result = nil
      expect { result = migrator.send(:migrate_tenant, 'acme') }.not_to(raise_error)
      expect(result.status).to(eq(:failed))
      expect(result.error.message).to(eq('boom'))
      expect(Apartment::Instrumentation).to(have_received(:warn)
        .with(/migrate_tenant_failed\.apartment subscriber raised RuntimeError: subscriber blew up/))
    ensure
      ActiveSupport::Notifications.unsubscribe('migrate_tenant_failed.apartment')
    end

    it 'emits the failure event from worker threads on the parallel path' do
      # The production path is parallel; a subscriber's StandardError here must
      # not pollute run_parallel's fatal_errors (which would make #run raise),
      # and the event must still fire from the worker thread. Primary runs first
      # (sequential) and succeeds; the failure is one of the two parallel tenants.
      call_count = Concurrent::AtomicFixnum.new(0)
      allow(mock_migration_context).to(receive(:migrate)) do
        raise(StandardError, 'boom') if call_count.increment == 2

        []
      end

      events = Concurrent::Array.new
      ActiveSupport::Notifications.subscribe('migrate_tenant_failed.apartment') { |e| events << e }

      run = described_class.new(threads: 2).run

      expect(run.failed.size).to(eq(1))
      expect(events.size).to(eq(1))
      expect(events.first.payload[:error]).to(be_a(StandardError))
      expect(events.first.payload[:tenant]).to(eq(run.failed.first.tenant))
    ensure
      ActiveSupport::Notifications.unsubscribe('migrate_tenant_failed.apartment')
    end

    it 'emits migrate_tenant_failed.apartment when the primary migration fails' do
      allow(mock_migration_context).to(receive(:migrate).and_raise(StandardError, 'db down'))

      events = []
      ActiveSupport::Notifications.subscribe('migrate_tenant_failed.apartment') { |e| events << e }

      run = described_class.new(threads: 0).run

      # Primary failure aborts the run, so exactly one failed event (the primary).
      expect(events.size).to(eq(1))
      expect(events.first.payload[:tenant]).to(eq('public'))
      expect(events.first.payload[:error]).to(be_a(StandardError))
      expect(run.results.map(&:status)).to(eq([:failed]))
    ensure
      ActiveSupport::Notifications.unsubscribe('migrate_tenant_failed.apartment')
    end
  end

  describe '#migrate_tenant Current.migrating lifecycle' do
    let(:mock_pool) do
      double('pool', migration_context: double(needs_migration?: false), release_connection: nil, lease_connection: nil)
    end

    it 'sets Current.migrating = true before Tenant.switch' do
      migrating_value_during_switch = nil
      allow(Apartment::Tenant).to(receive(:switch)) do |&block|
        migrating_value_during_switch = Apartment::Current.migrating
        block&.call
      end
      allow(ActiveRecord::Base).to(receive(:connection_pool).and_return(mock_pool))

      migrator = described_class.new
      migrator.send(:migrate_tenant, 'acme')

      expect(migrating_value_during_switch).to(be(true))
    end

    it 'clears Current.migrating after migrate_tenant completes' do
      allow(Apartment::Tenant).to(receive(:switch).and_yield)
      allow(ActiveRecord::Base).to(receive(:connection_pool).and_return(mock_pool))

      migrator = described_class.new
      migrator.send(:migrate_tenant, 'acme')

      expect(Apartment::Current.migrating).to(be_falsey)
    end

    it 'clears Current.migrating even on error' do
      allow(Apartment::Tenant).to(receive(:switch).and_raise(StandardError, 'boom'))

      migrator = described_class.new
      migrator.send(:migrate_tenant, 'acme')

      expect(Apartment::Current.migrating).to(be_falsey)
    end
  end

  describe '.with_migration_role' do
    it 'yields without connected_to when ddl_role is nil' do
      expect(ActiveRecord::Base).not_to(receive(:connected_to))
      described_class.with_migration_role { 'result' }
    end

    it 'wraps in connected_to when ddl_role is set' do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.default_tenant = 'public'
        c.ddl_role = :db_manager
      end
      expect(ActiveRecord::Base).to(receive(:connected_to).with(role: :db_manager).and_yield)
      described_class.with_migration_role { 'result' }
    end

    it 'is accessible as a private instance method (delegates to class method)' do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.default_tenant = 'public'
        c.ddl_role = :db_manager
      end
      migrator = described_class.new
      expect(ActiveRecord::Base).to(receive(:connected_to).with(role: :db_manager).and_yield)
      migrator.send(:with_migration_role) { 'result' }
    end
  end

  describe '#evict_migration_pools' do
    it 'evicts pools by ddl_role and deregisters shards' do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.default_tenant = 'public'
        c.ddl_role = :db_manager
      end
      pool_manager = instance_double(Apartment::PoolManager)
      allow(Apartment).to(receive(:pool_manager).and_return(pool_manager))
      allow(pool_manager).to(receive(:evict_by_role).with(:db_manager).and_return([['acme:db_manager', double]]))
      allow(Apartment).to(receive(:deregister_shard))

      migrator = described_class.new
      migrator.send(:evict_migration_pools)

      expect(pool_manager).to(have_received(:evict_by_role).with(:db_manager))
      expect(Apartment).to(have_received(:deregister_shard).with('acme:db_manager'))
    end

    it 'no-ops when ddl_role is nil' do
      migrator = described_class.new
      expect(Apartment).not_to(receive(:pool_manager))
      migrator.send(:evict_migration_pools)
    end
  end

  describe '#migrate_one' do
    let(:migrator) { described_class.new }
    let(:mock_migration_context) { instance_double('ActiveRecord::MigrationContext') }
    let(:mock_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool') }
    let(:mock_connection) { double('connection') }

    before do
      allow(ActiveRecord::Base).to(receive_messages(connection_pool: mock_pool, lease_connection: mock_connection))
      allow(mock_connection).to(receive(:instance_variable_get).and_return(true))
      allow(mock_connection).to(receive(:instance_variable_set))
      allow(mock_connection).to(receive(:instance_variable_defined?)
        .with(:@advisory_locks_enabled).and_return(true))
      allow(mock_pool).to(receive(:migration_context).and_return(mock_migration_context))
      allow(mock_pool).to(receive(:release_connection))
      allow(mock_pool).to(receive(:lease_connection))
      allow(mock_migration_context).to(receive_messages(needs_migration?: true, migrate: []))
      allow(Apartment::Instrumentation).to(receive(:instrument))
      allow(Apartment::Tenant).to(receive(:switch)) { |_tenant, &block| block.call }
    end

    it 'takes the pass lock before migrating and releases it afterwards' do
      expect(pass_lock).to(receive(:acquire!).ordered)
      expect(mock_migration_context).to(receive(:migrate).ordered.and_return([]))
      expect(pass_lock).to(receive(:release).ordered)
      migrator.migrate_one('acme')
    end

    it 'builds the pass lock from the primary config when called inside the tenant' do
      allow(ActiveRecord::Base).to(receive(:connection_db_config)) do
        Apartment::Current.tenant ? :tenant_db_config : :primary_db_config
      end
      Apartment::Current.set(tenant: 'acme') { migrator.migrate_one('acme') }
      expect(Apartment::MigrationLock).to(have_received(:new).with(:primary_db_config))
    end

    it 'returns a single Result for the given tenant' do
      result = migrator.migrate_one('acme')
      expect(result).to(be_a(Apartment::Migrator::Result))
      expect(result.tenant).to(eq('acme'))
      expect(result.status).to(eq(:success))
    end

    it 'switches to the given tenant' do
      migrator.migrate_one('acme')
      expect(Apartment::Tenant).to(have_received(:switch).with('acme'))
    end

    it 'sets Current.migrating during execution' do
      migrating_during = nil
      allow(Apartment::Tenant).to(receive(:switch)) do |&block|
        migrating_during = Apartment::Current.migrating
        block&.call
      end
      migrator.migrate_one('acme')
      expect(migrating_during).to(be(true))
    end

    it 'clears Current.migrating after completion' do
      migrator.migrate_one('acme')
      expect(Apartment::Current.migrating).to(be_falsey)
    end

    it 'disables advisory locks' do
      migrator.migrate_one('acme')
      expect(mock_connection).to(have_received(:instance_variable_set)
        .with(:@advisory_locks_enabled, false))
    end

    it 'instruments the migration' do
      migrator.migrate_one('acme')
      expect(Apartment::Instrumentation).to(have_received(:instrument)
        .with(:migrate_tenant, hash_including(tenant: 'acme')))
    end

    it 'returns :skipped when no pending migrations' do
      allow(mock_migration_context).to(receive(:needs_migration?).and_return(false))
      result = migrator.migrate_one('acme')
      expect(result.status).to(eq(:skipped))
    end

    it 'captures errors and returns :failed' do
      allow(mock_migration_context).to(receive(:migrate).and_raise(StandardError, 'boom'))
      result = migrator.migrate_one('acme')
      expect(result.status).to(eq(:failed))
      expect(result.error.message).to(eq('boom'))
    end

    it 'respects version parameter' do
      migrator = described_class.new(version: 20_260_401_000_000)
      expect(mock_migration_context).to(receive(:migrate).with(20_260_401_000_000).and_return([]))
      migrator.migrate_one('acme')
    end

    it 'calls evict_migration_pools in ensure' do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.default_tenant = 'public'
        c.ddl_role = :db_manager
      end
      pool_manager = instance_double(Apartment::PoolManager)
      allow(Apartment).to(receive(:pool_manager).and_return(pool_manager))
      allow(pool_manager).to(receive(:evict_by_role).and_return([]))

      migrator = described_class.new
      migrator.migrate_one('acme')

      expect(pool_manager).to(have_received(:evict_by_role).with(:db_manager))
    end
  end

  describe '#run with threads > 0' do
    let(:migrator) { described_class.new(threads: 4) }
    let(:mock_migration_context) { instance_double('ActiveRecord::MigrationContext') }
    let(:mock_pool) { instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool') }
    let(:mock_connection) { double('connection') }

    before do
      Apartment.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { (1..8).map { |i| "tenant_#{i}" } }
        c.default_tenant = 'public'
      end

      allow(ActiveRecord::Base).to(receive_messages(connection_pool: mock_pool, lease_connection: mock_connection))
      allow(mock_connection).to(receive(:instance_variable_get).and_return(true))
      allow(mock_connection).to(receive(:instance_variable_set))
      allow(mock_connection).to(receive(:instance_variable_defined?)
        .with(:@advisory_locks_enabled).and_return(true))
      allow(mock_pool).to(receive(:migration_context).and_return(mock_migration_context))
      allow(mock_pool).to(receive(:release_connection))
      allow(mock_pool).to(receive(:lease_connection))
      allow(mock_migration_context).to(receive_messages(needs_migration?: true, migrate: []))
      allow(Apartment::Instrumentation).to(receive(:instrument))
      allow(Apartment::Tenant).to(receive(:switch)) { |_tenant, &block| block.call }
    end

    it 'migrates all tenants plus primary' do
      result = migrator.run
      expect(result.results.size).to(eq(9))
    end

    it 'records thread count in MigrationRun' do
      result = migrator.run
      expect(result.threads).to(eq(4))
    end

    it 'captures tenant errors without halting parallel run' do
      call_count = Concurrent::AtomicFixnum.new(0)
      allow(mock_migration_context).to(receive(:migrate)) do
        raise(StandardError, 'boom') if call_count.increment == 3

        []
      end
      result = migrator.run
      expect(result.failed.size).to(eq(1))
      expect(result.results.size).to(eq(9))
    end
  end

  describe 'advisory-lock ivar contract' do
    # with_advisory_locks_disabled pokes the private @advisory_locks_enabled
    # ivar because Rails has no public setter. This locks the contract: if a
    # future Rails renames or relocates the ivar, this fails in CI instead of
    # silently serializing parallel tenant migrations (issue #298). Runs against
    # a real in-memory SQLite connection on a SWAPPED, isolated connection
    # handler so it never mutates AR::Base's global default connection (other
    # specs depend on it — removing it caused order-dependent failures). Mirrors
    # the hermetic handler swap in spec/integration/v4/support.rb. Skips if the
    # sqlite3 adapter is unavailable in the bundle.
    it 'a real ActiveRecord connection defines @advisory_locks_enabled' do
      old_handler = ActiveRecord::Base.connection_handler
      new_handler = ActiveRecord::ConnectionAdapters::ConnectionHandler.new
      ActiveRecord::Base.connection_handler = new_handler
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
      conn = ActiveRecord::Base.lease_connection
      expect(conn.instance_variable_defined?(Apartment::Migrator::ADVISORY_LOCKS_IVAR)).to(be(true))
    rescue LoadError, ActiveRecord::AdapterNotFound, ActiveRecord::ConnectionNotEstablished => e
      skip("sqlite3 adapter unavailable in this bundle: #{e.class}")
    ensure
      # Restore the global handler FIRST so a failure while clearing the
      # throwaway handler can never leave AR::Base pointing at it (the exact
      # leak this test previously caused). Clearing the discarded handler is
      # best-effort cleanup of its in-memory sqlite connection.
      ActiveRecord::Base.connection_handler = old_handler if old_handler
      begin
        new_handler&.clear_all_connections!
      rescue StandardError => e
        warn "[advisory-lock contract] clear_all_connections! failed: #{e.message}"
      end
    end
  end
end
