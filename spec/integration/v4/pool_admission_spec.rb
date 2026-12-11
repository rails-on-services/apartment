# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'

# Admission under a pool cap must not evict a pool another caller has just built
# and not yet checked out from (#530). The unit specs fake a pool's connection
# list; these use ActiveRecord's own pools, because both failures live in what
# Rails does to an evicted pool: a checkout after eviction raises, and an
# eviction during the first checkout takes the connection back.
# See docs/designs/pool-admission-control.md.
#
#   bundle exec appraisal rails-8.1-sqlite3 rspec spec/integration/v4/pool_admission_spec.rb
RSpec.describe('v4 pool admission of a pool not yet checked out', :integration) do
  before(:all) do
    skip('requires ActiveRecord + database gem') unless V4_INTEGRATION_AVAILABLE
  end

  include V4IntegrationHelper

  let(:tmp_dir) { Dir.mktmpdir('apartment_pool_admission') }
  let(:test_tenants) { %w[admit_pending_a admit_pending_b admit_pending_c] }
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

  def pool_key(tenant)
    Apartment.pool_key(tenant, ActiveRecord::Base.current_role)
  end

  before do
    V4IntegrationHelper.ensure_test_database! unless V4IntegrationHelper.sqlite?
    @connection_config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)
    configure_apartment
    test_tenants.each { |t| Apartment.adapter.create(t) }

    # Reconfiguring clears every pool the creates left behind. A cap of two with
    # A's pool leased leaves B's pool as the only candidate when C's is built.
    configure_apartment(max_tenant_pools: 2)
    @subscriber = ActiveSupport::Notifications.subscribe('cap_unmet.apartment') { |*, p| cap_unmets << p }
    Apartment::Tenant.switch(test_tenants.first) { ActiveRecord::Base.lease_connection }
  end

  after do
    ActiveSupport::Notifications.unsubscribe(@subscriber) if @subscriber
    Apartment::Tenant.switch(test_tenants.first) { ActiveRecord::Base.connection_pool.release_connection }
    Apartment::Tenant.reset
    V4IntegrationHelper.cleanup_tenants!(test_tenants, Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    if V4IntegrationHelper.sqlite?
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
      FileUtils.rm_rf(tmp_dir)
    end
  end

  # The single-thread stand-in from #530: B's pool is resolved and not yet used
  # when building C's pool needs a slot. Evicted, B's first checkout raised
  # ConnectionNotEstablished, since Rails' remove_connection_pool turns off the
  # pool's automatic_reconnect.
  it 'keeps a pool that is resolved and not yet checked out' do
    _, tenant_b, tenant_c = test_tenants
    pool_b = Apartment::Tenant.switch(tenant_b) { ActiveRecord::Base.connection_pool }

    Apartment::Tenant.switch(tenant_c) { ActiveRecord::Base.connection_pool }

    expect(pool_b.with_connection { |conn| conn.select_value('SELECT 1') }).to(eq(1))
    expect(Apartment.pool_manager.peek(pool_key(tenant_b))).to(equal(pool_b))
    expect(cap_unmets.last[:skipped]).to(include(in_use: 1, pending: 1))
  end

  # moskvin's case on #530: the admission lands while B's first checkout is still
  # inside new_connection. The evictor's disconnect! waited for that connection
  # (up to twice checkout_timeout), then took it back, and B's next query
  # reconnected it outside every pool. The gate stays closed until admission has
  # finished, so the checkout cannot complete first and turn B :in_use, which
  # would let the unprotected code pass.
  it 'does not take back the connection a first checkout is still opening' do
    _, tenant_b, tenant_c = test_tenants
    pool_b = Apartment::Tenant.switch(tenant_b) { ActiveRecord::Base.connection_pool }
    opening = Queue.new
    gate = Queue.new
    allow(pool_b).to(receive(:new_connection).and_wrap_original do |original|
      opening << true
      gate.pop
      original.call
    end)

    checked_out = Queue.new
    release = Queue.new
    first_checkout = Thread.new do # rubocop:disable ThreadSafety/NewThread
      conn = pool_b.checkout
      checked_out << conn
      release.pop
    ensure
      pool_b.checkin(conn) if conn
    end
    raise('first checkout never reached new_connection') unless opening.pop(timeout: 5)

    admission = Thread.new do # rubocop:disable ThreadSafety/NewThread
      Apartment::Tenant.switch(tenant_c) { ActiveRecord::Base.connection_pool }
    end
    admitted_while_opening = admission.join(5)
    gate << true
    conn_b = checked_out.pop(timeout: 5)
    admission.join(15)

    expect(pool_b.connections).to(eq([conn_b]))
    expect(Apartment.pool_manager.peek(pool_key(tenant_b))).to(equal(pool_b))
    expect(admitted_while_opening).not_to(be_nil)
  ensure
    gate&.push(true)
    release&.push(true)
    first_checkout&.join(15)
    admission&.join(15)
  end
end
