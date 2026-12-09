# frozen_string_literal: true

require 'spec_helper'

# Minimal ActiveRecord stub for unit tests (no Rails loaded).
unless defined?(ActiveRecord::Base)
  module ActiveRecord
    class Base
      def self.connection_db_config
        raise('Stub: ActiveRecord::Base.connection_db_config not mocked')
      end
    end
  end
end

RSpec.describe(Apartment) do
  describe '.adapter' do
    context 'when not configured' do
      it 'raises ConfigurationError' do
        expect { described_class.adapter }.to(raise_error(
                                                Apartment::ConfigurationError, /not configured/
                                              ))
      end
    end

    context 'when manually set' do
      before do
        described_class.configure do |config|
          config.tenant_strategy = :schema
          config.tenants_provider = -> { [] }
        end
      end

      it 'returns the manually set adapter' do
        mock = double('Adapter')
        described_class.adapter = mock
        expect(described_class.adapter).to(eq(mock))
      end
    end

    context 'caching behavior' do
      before do
        described_class.configure do |config|
          config.tenant_strategy = :schema
          config.tenants_provider = -> { [] }
        end
      end

      it 'returns the same instance on subsequent calls' do
        mock = double('Adapter')
        described_class.adapter = mock
        expect(described_class.adapter).to(equal(described_class.adapter))
      end
    end
  end

  describe '.tenant_names' do
    it 'returns the result of calling config.tenants_provider' do
      tenants = %w[acme widgets]
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { tenants }
      end

      expect(described_class.tenant_names).to(eq(%w[acme widgets]))
    end

    it 'raises ConfigurationError when not configured' do
      described_class.clear_config
      expect { described_class.tenant_names }.to(raise_error(Apartment::ConfigurationError, /not configured/))
    end

    it 'raises ConfigurationError when tenants_provider returns a non-Enumerable' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { 42 }
      end

      expect do
        described_class.tenant_names
      end.to(raise_error(Apartment::ConfigurationError, /tenants_provider must return an Enumerable/))
    end

    it 'returns the override when Current.tenant_override is set' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { %w[ambient] }
      end

      Apartment::Tenant.with_tenants_provider(%w[overridden]) do
        expect(described_class.tenant_names).to(eq(%w[overridden]))
      end
      expect(described_class.tenant_names).to(eq(%w[ambient]))
    end
  end

  describe '.reset_tenant_pools!' do
    # Regression: reset_tenant_pools! is a pool-lifecycle method. It must not
    # touch Apartment::Current — that bag holds execution context (tenant,
    # previous_tenant, migrating, tenant_override), none of which is pool
    # state. A blanket Current.reset here clobbered the tenant_override set
    # by a with_tenants around-hook, silently breaking tenant iteration for
    # the whole example. See docs/designs/fixture-pool-lifecycle.md.
    it 'preserves a with_tenants override so tenant_names still scopes to it' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { %w[ambient] }
      end

      Apartment::Tenant.with_tenants('acme', 'widgets') do
        described_class.reset_tenant_pools!
        expect(described_class.tenant_names).to(eq(%w[acme widgets]))
      end
    end

    it 'does not reset Current tenant context' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end

      Apartment::Current.tenant = 'acme'
      Apartment::Current.previous_tenant = 'public'
      Apartment::Current.migrating = true
      Apartment::Current.tenant_override = %w[acme widgets]

      described_class.reset_tenant_pools!

      expect(Apartment::Current.tenant).to(eq('acme'))
      expect(Apartment::Current.previous_tenant).to(eq('public'))
      expect(Apartment::Current.migrating).to(be(true))
      expect(Apartment::Current.tenant_override).to(eq(%w[acme widgets]))
    end
  end

  describe '.excluded_models' do
    it 'delegates to config.excluded_models' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.excluded_models = %w[Account]
      end

      expect(described_class.excluded_models).to(eq(%w[Account]))
    end

    it 'raises ConfigurationError when not configured' do
      described_class.clear_config
      expect { described_class.excluded_models }.to(raise_error(Apartment::ConfigurationError, /not configured/))
    end
  end

  describe '.auto_migrate_tenants?' do
    around do |example|
      original = ENV.fetch('APARTMENT_AUTO_MIGRATE_TENANTS', nil)
      example.run
    ensure
      ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = original
    end

    def configure_with(auto_migrate_tenants:, env: nil)
      ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = env
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.auto_migrate_tenants = auto_migrate_tenants
      end
    end

    it 'answers config.auto_migrate_tenants when the environment variable is unset' do
      configure_with(auto_migrate_tenants: false)
      expect(described_class.auto_migrate_tenants?).to(be(false))

      configure_with(auto_migrate_tenants: true)
      expect(described_class.auto_migrate_tenants?).to(be(true))
    end

    it 'lets the environment variable turn it off over the config' do
      configure_with(auto_migrate_tenants: true, env: 'false')
      expect(described_class.auto_migrate_tenants?).to(be(false))
    end

    it 'lets the environment variable turn it on over the config' do
      configure_with(auto_migrate_tenants: false, env: 'true')
      expect(described_class.auto_migrate_tenants?).to(be(true))
    end

    it 'defers to the config when the environment variable is blank' do
      configure_with(auto_migrate_tenants: false, env: '  ')
      expect(described_class.auto_migrate_tenants?).to(be(false))
    end

    { ' FALSE ' => false, '0' => false, 'True' => true, '1' => true }.each do |value, answer|
      it "reads #{value.inspect} as #{answer}" do
        configure_with(auto_migrate_tenants: !answer, env: value)
        expect(described_class.auto_migrate_tenants?).to(be(answer))
      end
    end

    # A hook that asks must not skip work the operator meant to run, or run work they turned off
    it 'raises on any other value, whatever the config says' do
      configure_with(auto_migrate_tenants: false, env: 'nope')
      expect { described_class.auto_migrate_tenants? }
        .to(raise_error(Apartment::ConfigurationError, /APARTMENT_AUTO_MIGRATE_TENANTS.*"nope"/))
    end

    it 'reads the environment variable on every call' do
      configure_with(auto_migrate_tenants: true)
      expect(described_class.auto_migrate_tenants?).to(be(true))

      ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = '0'
      expect(described_class.auto_migrate_tenants?).to(be(false))
    end

    it 'raises ConfigurationError when not configured' do
      described_class.clear_config
      ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = 'true'
      expect { described_class.auto_migrate_tenants? }
        .to(raise_error(Apartment::ConfigurationError, /not configured/))
    end
  end

  describe '.clear_config' do
    it 'resets the adapter' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      described_class.adapter = double('Adapter')

      described_class.clear_config

      expect { described_class.adapter }.to(raise_error(Apartment::ConfigurationError))
    end

    it 'restores computed-path table_name on pinned models' do
      klass = Class.new(ActiveRecord::Base) do
        include Apartment::Model
      end
      stub_const('ComputedTeardown', klass)

      ComputedTeardown.pin_tenant
      klass.table_name = 'public.computed_teardowns'
      klass.apartment_mark_processed!(:computed)

      described_class.clear_config

      expect(klass.table_name).to(eq('computed_teardowns'))
      expect(klass.apartment_pinned_processed?).to(be(false))
    end

    it 'restores explicit-path table_name on pinned models' do
      klass = Class.new(ActiveRecord::Base) do
        include Apartment::Model
      end
      stub_const('ExplicitTeardown', klass)
      allow(klass).to(receive(:table_name=))

      ExplicitTeardown.pin_tenant
      klass.apartment_mark_processed!(:explicit, 'custom_jobs')

      described_class.clear_config

      expect(klass).to(have_received(:table_name=).with('custom_jobs'))
      expect(klass.apartment_pinned_processed?).to(be(false))
    end

    it 'handles separate-pool path (nil qualification_path) without error' do
      klass = Class.new(ActiveRecord::Base) do
        include Apartment::Model
      end
      stub_const('SeparatePoolTeardown', klass)

      SeparatePoolTeardown.pin_tenant
      klass.apartment_mark_processed!

      expect { described_class.clear_config }.not_to(raise_error)
      expect(klass.apartment_pinned_processed?).to(be(false))
    end

    # pin_tenant runs once, when a model's class body loads — it never re-runs.
    # Apartment.pinned_models is therefore the only record that a model is
    # pinned. clear_config must keep it: discarding it leaves every pinned model
    # registered-but-unprocessed after the next configure (it cannot rediscover
    # a class whose body already ran), which is the bug this guards against.
    it 'keeps pinned models registered across clear_config' do
      klass = Class.new(ActiveRecord::Base) do
        include Apartment::Model
      end
      stub_const('PinnedAcrossClear', klass)
      PinnedAcrossClear.pin_tenant

      described_class.clear_config

      expect(described_class.pinned_models).to(include(PinnedAcrossClear))
    end
  end

  describe '.configure' do
    it 'resets the adapter so it will be rebuilt' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      described_class.adapter = double('Adapter')

      # Reconfiguring should clear the cached adapter
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end

      # The adapter ivar should be nil (cleared), so lazy build will be attempted
      # on next access. Verify the old mock is gone by checking the ivar directly.
      expect(described_class.instance_variable_get(:@adapter)).to(be_nil)
    end
  end

  describe '.pool_reaper' do
    it 'is nil before configure' do
      expect(described_class.pool_reaper).to(be_nil)
    end

    it 'is an instance of PoolReaper after configure' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      expect(described_class.pool_reaper).to(be_a(Apartment::PoolReaper))
    end

    it 'is running after configure' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      expect(described_class.pool_reaper).to(be_running)
    end

    it 'is nil after clear_config' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      described_class.clear_config
      expect(described_class.pool_reaper).to(be_nil)
    end

    it 'wires reaper_interval and pool_idle_timeout independently' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.pool_idle_timeout = 300
        config.reaper_interval = 30
      end
      reaper = described_class.pool_reaper
      expect(reaper.interval).to(eq(30))
      expect(reaper.idle_timeout).to(eq(300))
    end

    it 'defaults the reaper interval to pool_idle_timeout for back-compat' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.pool_idle_timeout = 120
      end
      reaper = described_class.pool_reaper
      expect(reaper.interval).to(eq(120))
      expect(reaper.idle_timeout).to(eq(120))
    end
  end

  describe 'pool admission control wiring' do
    after { described_class.clear_config }

    it 'leaves the pool manager uncapped when max_total_connections is nil' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      expect(described_class.pool_manager.admission_controller).to(be_nil)
    end

    it 'wires the reaper as the admission controller when a cap is set' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.max_total_connections = 5
      end
      expect(described_class.pool_manager.admission_controller).to(eq(described_class.pool_reaper))
    end

    it 'wires admission from a derived connection ceiling (max_tenant_connections)' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.tenant_pool_size = 2
        config.max_tenant_connections = 10 # -> floor(10 / 2) = 5 pools
      end
      expect(described_class.pool_manager.admission_controller).to(eq(described_class.pool_reaper))
    end
  end

  describe '.configure teardown protection' do
    it 'completes reconfigure even if reaper stop raises' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end

      allow(described_class.pool_reaper).to(receive(:stop).and_raise(RuntimeError, 'timer boom'))

      expect do
        described_class.configure do |config|
          config.tenant_strategy = :schema
          config.tenants_provider = -> { [] }
          config.default_tenant = 'new_default'
        end
      end.not_to(raise_error)

      expect(described_class.config.default_tenant).to(eq('new_default'))
    end
  end

  describe 'build_adapter (private)' do
    before do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
    end

    context 'strategy resolution' do
      let(:db_config) { double('db_config', adapter: 'postgresql', configuration_hash: { adapter: 'postgresql' }) }

      before do
        allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(db_config))
      end

      it 'requires postgresql_schema_adapter for :schema strategy' do
        adapter = described_class.send(:build_adapter)
        expect(adapter).to(be_a(Apartment::Adapters::PostgresqlSchemaAdapter))
      end

      context 'with :database_name strategy' do
        before do
          described_class.configure do |config|
            config.tenant_strategy = :database_name
            config.tenants_provider = -> { [] }
          end
        end

        it 'instantiates PostgresqlDatabaseAdapter for postgresql' do
          allow(db_config).to(receive_messages(adapter: 'postgresql', configuration_hash: { adapter: 'postgresql' }))

          adapter = described_class.send(:build_adapter)
          expect(adapter).to(be_a(Apartment::Adapters::PostgresqlDatabaseAdapter))
        end

        it 'instantiates PostgresqlDatabaseAdapter for postgis' do
          allow(db_config).to(receive_messages(adapter: 'postgis', configuration_hash: { adapter: 'postgis' }))

          adapter = described_class.send(:build_adapter)
          expect(adapter).to(be_a(Apartment::Adapters::PostgresqlDatabaseAdapter))
        end

        it 'instantiates Mysql2Adapter for mysql2' do
          allow(db_config).to(receive_messages(adapter: 'mysql2', configuration_hash: { adapter: 'mysql2' }))

          adapter = described_class.send(:build_adapter)
          expect(adapter).to(be_a(Apartment::Adapters::Mysql2Adapter))
        end

        it 'instantiates TrilogyAdapter for trilogy' do
          allow(db_config).to(receive_messages(adapter: 'trilogy', configuration_hash: { adapter: 'trilogy' }))

          adapter = described_class.send(:build_adapter)
          expect(adapter).to(be_a(Apartment::Adapters::TrilogyAdapter))
        end

        it 'instantiates Sqlite3Adapter for sqlite3' do
          allow(db_config).to(receive_messages(adapter: 'sqlite3', configuration_hash: { adapter: 'sqlite3' }))

          adapter = described_class.send(:build_adapter)
          expect(adapter).to(be_a(Apartment::Adapters::Sqlite3Adapter))
        end

        it 'raises AdapterNotFound for unknown database adapter' do
          allow(db_config).to(receive(:adapter).and_return('oracle'))
          expect { described_class.send(:build_adapter) }.to(
            raise_error(Apartment::AdapterNotFound, /No adapter for database: oracle/)
          )
        end
      end

      context 'with unsupported strategy' do
        it 'raises AdapterNotFound for :shard strategy' do
          described_class.configure do |config|
            config.tenant_strategy = :shard
            config.tenants_provider = -> { [] }
          end
          expect { described_class.send(:build_adapter) }.to(
            raise_error(Apartment::AdapterNotFound, /Strategy shard not yet implemented/)
          )
        end

        it 'raises AdapterNotFound for :database_config strategy' do
          described_class.configure do |config|
            config.tenant_strategy = :database_config
            config.tenants_provider = -> { [] }
          end
          expect { described_class.send(:build_adapter) }.to(
            raise_error(Apartment::AdapterNotFound, /Strategy database_config not yet implemented/)
          )
        end
      end
    end

    context 'with a concrete adapter class available' do
      let(:db_config) { double('db_config', adapter: 'postgresql', configuration_hash: { adapter: 'postgresql' }) }
      let(:fake_adapter_instance) { double('adapter_instance') }
      let(:fake_adapter_class) { class_double('Apartment::Adapters::PostgresqlSchemaAdapter').as_stubbed_const }

      before do
        allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(db_config))
        allow(described_class).to(receive(:require_relative))
        stub_const('Apartment::Adapters::PostgresqlSchemaAdapter', fake_adapter_class)
        allow(fake_adapter_class).to(receive(:new).and_return(fake_adapter_instance))
      end

      it 'instantiates the adapter with the connection configuration hash' do
        result = described_class.send(:build_adapter)
        expect(fake_adapter_class).to(have_received(:new).with({ adapter: 'postgresql' }))
        expect(result).to(eq(fake_adapter_instance))
      end

      it 'caches the adapter on subsequent .adapter calls' do
        first = described_class.adapter
        second = described_class.adapter
        expect(first).to(equal(second))
        expect(fake_adapter_class).to(have_received(:new).once)
      end
    end
  end

  describe '.deregister_shard' do
    before do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
    end

    it 'calls remove_connection_pool with the role parsed from the composite key' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      allow(ActiveRecord).to(receive(:writing_role).and_return(:writing))

      described_class.deregister_shard('acme:db_manager')

      prefix = described_class.config.shard_key_prefix
      expect(handler).to(have_received(:remove_connection_pool).with(
                           'ActiveRecord::Base',
                           role: :db_manager,
                           shard: :"#{prefix}_acme:db_manager"
                         ))
    end

    it 'falls back to writing_role when pool_key has no colon' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      allow(ActiveRecord).to(receive(:writing_role).and_return(:writing))

      described_class.deregister_shard('acme')

      prefix = described_class.config.shard_key_prefix
      expect(handler).to(have_received(:remove_connection_pool).with(
                           'ActiveRecord::Base',
                           role: :writing,
                           shard: :"#{prefix}_acme"
                         ))
    end

    it 'is a no-op when config is nil' do
      described_class.clear_config
      expect { described_class.deregister_shard('acme') }.not_to(raise_error)
    end

    # Deregistering from AR while PoolManager still holds the pool wedges the
    # tenant for the life of the process: the manager keeps handing back a pool
    # AR has forgotten, so every switch raises ConnectionNotEstablished. The two
    # registries must not be able to disagree.
    # See docs/designs/out-of-band-tenant-ddl.md.
    it 'also removes the pool from PoolManager, so the two registries cannot diverge' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      described_class.pool_manager.fetch_or_create('acme:writing') { pool }

      described_class.deregister_shard('acme:writing')

      expect(described_class.pool_manager.tracked?('acme:writing')).to(be(false))
    end

    it 'removes only the named pool key, leaving the tenant\'s other roles alone' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      writing = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      reading = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      described_class.pool_manager.fetch_or_create('acme:writing') { writing }
      described_class.pool_manager.fetch_or_create('acme:reading') { reading }

      described_class.deregister_shard('acme:writing')

      expect(described_class.pool_manager.tracked?('acme:reading')).to(be(true))
    end

    # AR only disconnects a pool it actually finds registered (ConnectionHandler
    # #disconnect_pool_from_pool_manager: `pool_config.disconnect!` guarded by
    # `if pool_config`). A pool can sit in PoolManager with NO matching AR
    # registration — the integration suite swaps the ConnectionHandler per example,
    # and teardown reconfigures. Since we now remove it from the manager, the
    # trailing `PoolManager#clear` in reset_tenant_pools! no longer sees it, so if
    # we did not disconnect it here its connections would leak silently.
    it 'disconnects the pool it removed, even when AR has no matching registration' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool)) # AR finds nothing: no disconnect from AR
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      allow(pool).to(receive(:disconnect!))
      described_class.pool_manager.fetch_or_create('acme:writing') { pool }

      described_class.deregister_shard('acme:writing')

      expect(pool).to(have_received(:disconnect!))
    end

    # PoolManager's @pools is a Concurrent::Map whose MRI backend guards
    # compute_if_absent and delete with the SAME non-reentrant mutex. deregister_shard
    # removes from the manager, so calling it inside a create block deadlocks; the
    # AR-only form is what the create block (ConnectionHandling's post-establish
    # rescue) must use. Pinning both halves: the hazard is real, and the escape is safe.
    it 'deadlocks if called from inside a PoolManager create block (why deregister_ar_shard exists)' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')

      expect do
        described_class.pool_manager.fetch_or_create('acme:writing') do
          described_class.deregister_shard('acme:writing')
          pool
        end
      end.to(raise_error(ThreadError, /recursive locking/))
    end

    # Private on purpose (a reachable half-operation is the footgun this seam closes),
    # so the one legitimate caller — ConnectionHandling's post-establish rescue —
    # reaches it with send, exactly as this spec does.
    it 'deregister_ar_shard is safe inside a PoolManager create block' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')

      expect do
        described_class.pool_manager.fetch_or_create('acme:writing') do
          described_class.send(:deregister_ar_shard, 'acme:writing')
          pool
        end
      end.not_to(raise_error)

      expect(handler).to(have_received(:remove_connection_pool))
    end

    it 'keeps the AR-only half private, so it cannot be called as a shard helper' do
      expect(described_class).not_to(respond_to(:deregister_ar_shard))
    end

    # PoolReaper#evict_tenant, Migrator#evict_migration_pools and AbstractAdapter#drop
    # all remove the pool from the manager THEMSELVES and then call deregister_shard —
    # whose own removal therefore returns nil, leaving it nothing to disconnect. If AR
    # has no matching registration either (handler drift), nobody closes the pool and
    # the backend leaks. Each of those callers disconnects what it removed; this pins
    # the shared helper they rely on.
    it 'disconnect_removed_pool closes a pool its caller already removed' do
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      allow(pool).to(receive(:disconnect!))

      described_class.disconnect_removed_pool(pool, 'acme:writing')

      expect(pool).to(have_received(:disconnect!))
    end

    it 'disconnect_removed_pool tolerates nil (nothing was removed)' do
      expect { described_class.disconnect_removed_pool(nil, 'acme:writing') }.not_to(raise_error)
    end

    it 'survives a pool that raises on disconnect' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool))
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      allow(pool).to(receive(:disconnect!).and_raise(StandardError, 'already gone'))
      described_class.pool_manager.fetch_or_create('acme:writing') { pool }

      expect { described_class.deregister_shard('acme:writing') }.not_to(raise_error)
      expect(handler).to(have_received(:remove_connection_pool)) # AR removal still runs
    end

    # The manager removal must happen even if AR's removal blows up: landing in
    # the "manager forgot, AR remembers" state leaks a registration but self-heals
    # on the next access, whereas the reverse state wedges the tenant permanently.
    it 'forgets the pool even when AR deregistration raises' do
      handler = instance_double('ActiveRecord::ConnectionAdapters::ConnectionHandler')
      allow(ActiveRecord::Base).to(receive(:connection_handler).and_return(handler))
      allow(handler).to(receive(:remove_connection_pool).and_raise(StandardError, 'boom'))
      pool = instance_double('ActiveRecord::ConnectionAdapters::ConnectionPool')
      described_class.pool_manager.fetch_or_create('acme:writing') { pool }

      expect { described_class.deregister_shard('acme:writing') }.not_to(raise_error)
      expect(described_class.pool_manager.tracked?('acme:writing')).to(be(false))
    end
  end

  describe '.detect_database_adapter (private)' do
    it 'returns the adapter string from ActiveRecord connection config' do
      db_config = double('db_config', adapter: 'postgresql')
      allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(db_config))

      result = described_class.send(:detect_database_adapter)
      expect(result).to(eq('postgresql'))
    end
  end

  # The build reads the DEFAULT connection's config. Reading it under a live tenant
  # goes through the tenant-aware pool lookup, which asks Apartment.adapter for
  # shared_pinned_connection? — the adapter this build has not finished producing. That
  # recursed to SystemStackError on the first tenant switch of any process that had not
  # already built the adapter.
  describe '.default_connection_db_config (private)' do
    let(:db_config) { double('db_config', adapter: 'postgresql', configuration_hash: { adapter: 'postgresql' }) }

    before do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
    end

    it 'resolves with the tenant unset, and restores it', :aggregate_failures do
      observed = :never_called
      allow(ActiveRecord::Base).to(receive(:connection_db_config)) do
        observed = Apartment::Current.tenant
        db_config
      end
      Apartment::Current.tenant = 'acme'

      described_class.send(:default_connection_db_config)

      expect(observed).to(be_nil)
      expect(Apartment::Current.tenant).to(eq('acme'))
    end

    it 'lets a build complete with a tenant current' do
      allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(db_config))
      Apartment::Current.tenant = 'acme'

      expect(described_class.send(:build_adapter)).to(be_a(Apartment::Adapters::PostgresqlSchemaAdapter))
    end
  end

  # The backstop for any future circle of the same shape: a sentence rather than a
  # stack dump. Simulated by having the config read ask for the adapter again, which
  # is exactly what the tenant-aware pool lookup used to do.
  describe '.adapter re-entrancy' do
    it 'raises a ConfigurationError instead of recursing' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      allow(ActiveRecord::Base).to(receive(:connection_db_config)) { described_class.adapter }

      expect { described_class.adapter }.to(
        raise_error(Apartment::ConfigurationError, /re-entered while the adapter was still being built/)
      )
    end

    it 'clears the latch, so a later build still works' do
      described_class.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
      end
      db_config = double('db_config', adapter: 'postgresql', configuration_hash: { adapter: 'postgresql' })
      allow(ActiveRecord::Base).to(receive(:connection_db_config)) { described_class.adapter }
      expect { described_class.adapter }.to(raise_error(Apartment::ConfigurationError))

      allow(ActiveRecord::Base).to(receive(:connection_db_config).and_return(db_config))
      expect(described_class.adapter).to(be_a(Apartment::Adapters::PostgresqlSchemaAdapter))
    end
  end

  describe '.tenant_validator' do
    it 'returns an always-true callable when config.tenant_validator is false' do
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.tenant_validator = false
      end
      expect(described_class.tenant_validator.call('anything')).to(be(true))
    end

    it 'returns the configured callable when one is set' do
      custom = ->(name) { name == 'acme' }
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
        c.tenant_validator = custom
      end
      expect(described_class.tenant_validator).to(equal(custom))
    end

    it 'returns a built-in TenantValidator when unset, memoized per process' do
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
      end
      first = described_class.tenant_validator
      expect(first).to(be_a(Apartment::TenantValidator))
      expect(described_class.tenant_validator).to(equal(first))
    end

    it 'discards the built-in validator on clear_config' do
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
      end
      first = described_class.tenant_validator
      described_class.clear_config
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
      end
      expect(described_class.tenant_validator).not_to(equal(first))
    end

    it 'builds the built-in validator once under concurrent first access' do
      described_class.configure do |c|
        c.tenant_strategy = :schema
        c.tenants_provider = -> { [] }
      end
      call_count = Concurrent::AtomicFixnum.new(0)
      original = Apartment::TenantValidator.method(:new)
      allow(Apartment::TenantValidator).to(receive(:new)) do
        call_count.increment
        sleep(0.02) # widen the race window so an unsynchronized ||= is caught
        original.call
      end

      Array.new(20) { Thread.new { described_class.tenant_validator } }.each(&:join)

      expect(call_count.value).to(eq(1))
    end
  end
end
