# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'
require 'rack/mock_request'

# A Rack body is iterated by the server after the middleware stack has
# returned. A body that does its work lazily (a streamed template, an
# Enumerator, ActionController::Live's buffer) therefore runs its queries
# after the elevator's own #call has returned. This spec drives the elevator
# the way a server does: call, then iterate the body, then close it.
RSpec.describe('Elevator tenant across a streamed response body', :integration,
               skip: (V4_INTEGRATION_AVAILABLE ? false : 'requires ActiveRecord + database gem')) do
  include V4IntegrationHelper

  let(:tmp_dir) { Dir.mktmpdir('apartment_streamed_body') }
  let(:tenant) { 'streamed_tenant' }
  let(:env) { Rack::MockRequest.env_for("http://#{tenant}.example.com/") }

  before do
    V4IntegrationHelper.ensure_test_database! unless V4IntegrationHelper.sqlite?
    config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)
    V4IntegrationHelper.create_test_table!

    stub_const('Widget', Class.new(ActiveRecord::Base) { self.table_name = 'widgets' })

    tenant_name = tenant
    Apartment.configure do |c|
      c.tenant_strategy = V4IntegrationHelper.tenant_strategy
      c.tenants_provider = -> { [tenant_name] }
      c.default_tenant = V4IntegrationHelper.default_tenant
      c.check_pending_migrations = false
    end

    Apartment.adapter = V4IntegrationHelper.build_adapter(config)
    Apartment.activate!

    Apartment.adapter.create(tenant)
    Apartment::Tenant.switch(tenant) do
      V4IntegrationHelper.create_test_table!('widgets', connection: ActiveRecord::Base.connection)
      Widget.create!(name: 'one')
      Widget.create!(name: 'two')
    end
  end

  after do
    V4IntegrationHelper.cleanup_tenants!([tenant], Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    if V4IntegrationHelper.sqlite?
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
      FileUtils.rm_rf(tmp_dir)
    end
  end

  def elevator_for(app)
    resolved = tenant
    Apartment::Elevators::Generic.new(app, ->(_request) { resolved })
  end

  # Each chunk names the tenant it ran in and that tenant's row count, so a
  # body that runs in the default tenant reads "<default>:0", not "<tenant>:2".
  def lazy_body
    Enumerator.new { |chunks| chunks << "#{Apartment::Tenant.current}:#{Widget.count}" }
  end

  it 'runs a lazily iterated body in the request tenant' do
    _status, _headers, body = elevator_for(->(_env) { [200, {}, lazy_body] }).call(env)

    chunks = body.enum_for(:each).to_a # a Rack server reads a body only through #each
    body.close if body.respond_to?(:close)

    expect(chunks).to(eq(["#{tenant}:2"]))
  end

  it 'keeps the tenant until the body closes, then restores the previous one' do
    _status, _headers, body = elevator_for(->(_env) { [200, {}, []] }).call(env)

    expect(Apartment::Current.tenant).to(eq(tenant))
    body.close
    expect(Apartment::Current.tenant).to(be_nil)
  end

  it 'restores the previous tenant when the app raises' do
    elevator = elevator_for(->(_env) { raise(ArgumentError, 'app failure') })

    expect { elevator.call(env) }.to(raise_error(ArgumentError, 'app failure'))
    expect(Apartment::Current.tenant).to(be_nil)
  end
end
