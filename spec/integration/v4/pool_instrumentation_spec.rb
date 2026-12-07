# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'

# The pool events read from real connections, which the unit specs can only fake:
# what ActiveRecord reports as in_use? and open_transactions for a leased
# connection and for one inside a transaction, and that every cold pool build
# emits pool_create. See docs/observability.md.
#
#   bundle exec appraisal rails-8.1-sqlite3 rspec spec/integration/v4/pool_instrumentation_spec.rb
RSpec.describe('v4 pool instrumentation', :integration) do
  before(:all) do
    skip('requires ActiveRecord + database gem') unless V4_INTEGRATION_AVAILABLE
  end

  include V4IntegrationHelper

  let(:tmp_dir) { Dir.mktmpdir('apartment_pool_instrumentation') }
  let(:test_tenants) { %w[pool_instr_a pool_instr_b pool_instr_c] }
  let(:pool_creates) { [] }
  let(:cap_unmets) { [] }

  def configure_apartment(**overrides)
    Apartment.configure do |c|
      c.tenant_strategy = V4IntegrationHelper.tenant_strategy
      c.tenants_provider = -> { test_tenants }
      c.default_tenant = V4IntegrationHelper.default_tenant
      c.check_pending_migrations = false
      overrides.each { |key, value| c.public_send(:"#{key}=", value) }
    end
    # configure tears down the adapter; re-set it before activate! (see
    # migrator_connection_release_spec.rb for why the lazy accessor won't do).
    Apartment.adapter = V4IntegrationHelper.build_adapter(@connection_config)
    Apartment.activate!
  end

  before do
    V4IntegrationHelper.ensure_test_database! unless V4IntegrationHelper.sqlite?
    @connection_config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)
    configure_apartment
    test_tenants.each { |t| Apartment.adapter.create(t) }

    # Reconfiguring clears every pool the creates left behind, so the cap and the
    # event counts below start from an empty pool manager.
    configure_apartment(max_tenant_pools: 2)

    @subscribers = [
      ActiveSupport::Notifications.subscribe('pool_create.apartment') { |*, p| pool_creates << p[:tenant] },
      ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |*, p| cap_unmets << p },
    ]
  end

  after do
    @subscribers&.each { |s| ActiveSupport::Notifications.unsubscribe(s) }
    Apartment::Tenant.reset
    V4IntegrationHelper.cleanup_tenants!(test_tenants, Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    if V4IntegrationHelper.sqlite?
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
      FileUtils.rm_rf(tmp_dir)
    end
  end

  # A holds a transaction, B holds a bare lease, so building C's pool finds no
  # victim under a cap of two and soft-caps past it.
  it 'splits in_use into a leased pool and an open-transaction pool on cap_unmet' do
    tenant_a, tenant_b, tenant_c = test_tenants

    Apartment::Tenant.switch(tenant_a) do
      ActiveRecord::Base.transaction do
        Apartment::Tenant.switch(tenant_b) do
          ActiveRecord::Base.lease_connection.select_value('SELECT 1')
          Apartment::Tenant.switch(tenant_c) { ActiveRecord::Base.connection_pool.with_connection { nil } }
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end
      end
    end

    expect(cap_unmets.size).to(eq(1))
    expect(cap_unmets.last[:skipped]).to(include(in_use: 2))
    expect(cap_unmets.last[:in_use_breakdown]).to(eq({ leased: 1, open_transaction: 1 }))
  end

  it 'emits pool_create once per pool built, and not on reuse' do
    within_cap = test_tenants.first(2)
    2.times do
      within_cap.each do |tenant|
        Apartment::Tenant.switch(tenant) { ActiveRecord::Base.connection_pool.with_connection { nil } }
      end
    end

    role = ActiveRecord::Base.current_role
    expect(pool_creates).to(eq(within_cap.map { |t| Apartment.pool_key(t, role) }))
  end

  # The pool is built and tracked before pool_create fires, so a raising
  # subscriber has nothing to undo. Propagated, it failed the first query in a
  # cold tenant, relabelled by connection_pool as a tenant-resolution failure.
  it 'does not fail the first query in a cold tenant when a pool_create subscriber raises' do
    allow(Apartment::Instrumentation).to(receive(:warn))
    @subscribers << ActiveSupport::Notifications.subscribe('pool_create.apartment') { raise('subscriber blew up') }

    value = Apartment::Tenant.switch(test_tenants.first) do
      ActiveRecord::Base.connection_pool.with_connection { |conn| conn.select_value('SELECT 1') }
    end

    expect(value).to(eq(1))
    expect(Apartment::Instrumentation).to(have_received(:warn).with(/pool_create\.apartment subscriber raised/))
  end
end
