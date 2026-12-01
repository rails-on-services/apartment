# frozen_string_literal: true

# Live streaming + tenant propagation requires the dummy Rails app + real
# PostgreSQL (the dummy app's database.yml is PG-only). Modeled on
# request_lifecycle_spec.rb.
#
# Run via:
#   DATABASE_ENGINE=postgresql bundle exec appraisal rails-8.1-postgresql \
#     rspec spec/integration/v4/live_streaming_spec.rb

require 'spec_helper'
require_relative 'support'

ENV['RAILS_ENV'] ||= 'test'

LIVE_STREAMING_DUMMY_AVAILABLE = begin
  require_relative('../../dummy/config/environment')
  require('rack/test')
  require('json')
  true
rescue LoadError, StandardError => e
  raise if ENV['REQUEST_LIFECYCLE_REQUIRED']

  warn "[live_streaming_spec] Skipping: #{e.message}"
  false
end

SKIP_LIVE_STREAMING_REASON =
  LIVE_STREAMING_DUMMY_AVAILABLE && V4IntegrationHelper.postgresql? ? false : 'requires dummy Rails app + PostgreSQL'

RSpec.describe(
  'ActionController::Live tenant propagation', :integration, :request_lifecycle,
  skip: SKIP_LIVE_STREAMING_REASON
) do
  include Rack::Test::Methods

  # Rails.application, plus one signal for the after-first-write action: once
  # the whole Rack stack (elevator included) has returned, push onto the
  # request's queue so the streaming thread can run its query. A request
  # without the queue passes through untouched.
  def app
    rails = Rails.application
    lambda do |env|
      rails.call(env).tap { env[StreamingController::RETURNED_ENV_KEY]&.push(true) }
    end
  end

  def stream_frames(response)
    response.body.scan(/^data: (.+)$/).map { |(json)| JSON.parse(json) }
  end

  def test_tenants = %w[acme widgets]

  def establish_apartment!
    load(Rails.root.join('config/initializers/apartment.rb'))
    Apartment.activate!
    Apartment::Tenant.init
  end

  def stream_payload(response)
    JSON.parse(response.body.sub(/\Adata:\s*/, '').strip)
  end

  before do
    establish_apartment!

    test_tenants.each do |tenant|
      Apartment.adapter.create(tenant)
    rescue Apartment::TenantExists
      nil
    end

    [Apartment.config.default_tenant, *test_tenants].each do |tenant|
      Apartment::Tenant.switch(tenant) do
        ActiveRecord::Base.connection.create_table(:users, force: true) do |t|
          t.string(:name)
        end
      end
    end

    Apartment::Tenant.switch('acme') do
      User.create!(name: 'A')
      User.create!(name: 'B')
      User.create!(name: 'C')
    end
    Apartment::Tenant.switch('widgets') { User.create!(name: 'X') }
  end

  after { Apartment::Current.reset }

  after(:all) do
    establish_apartment!
    test_tenants.each do |tenant|
      Apartment.adapter.drop(tenant)
    rescue StandardError
      nil
    end
    Apartment::Tenant.switch(Apartment.config.default_tenant) do
      ActiveRecord::Base.connection.drop_table(:users, if_exists: true)
    end
  ensure
    Apartment.clear_config
    Apartment::Current.reset
  end

  shared_examples 'propagates tenant into the Live stream' do
    it 'streams the acme tenant (3 users) inside response.stream.write' do
      header 'Host', 'acme.example.com'
      get '/stream'
      expect(last_response).to(be_ok)
      data = stream_payload(last_response)
      expect(data['tenant']).to(eq('acme'))
      expect(data['user_count']).to(eq(3))
    end

    it 'streams the widgets tenant (1 user) inside response.stream.write' do
      header 'Host', 'widgets.example.com'
      get '/stream'
      expect(last_response).to(be_ok)
      data = stream_payload(last_response)
      expect(data['tenant']).to(eq('widgets'))
      expect(data['user_count']).to(eq(1))
    end
  end

  # The first write commits the response and the request thread returns up the
  # Rack stack while the streaming thread keeps running. That thread shares the
  # request's CurrentAttributes instance (share_with copies the execution state
  # shallowly), so a tenant restored when the elevator's #call returns is
  # restored for the stream too.
  shared_examples 'keeps the tenant for queries after the first write' do
    # rack-test defaults to HTTP/1.0, for which Live falls back to a buffered
    # response that Rack::ETag drains at return; HTTP/1.1 gets a real stream.
    it 'queries acme after the request thread has returned' do
      header 'Host', 'acme.example.com'
      get '/stream_after_first_write', {},
          { 'SERVER_PROTOCOL' => 'HTTP/1.1', 'HTTP_VERSION' => 'HTTP/1.1',
            StreamingController::RETURNED_ENV_KEY => Queue.new }
      expect(last_response).to(be_ok)
      expect(stream_frames(last_response).last).to(eq('tenant' => 'acme', 'user_count' => 3))
    end
  end

  context 'under :thread isolation' do
    around do |example|
      original = ActiveSupport::IsolatedExecutionState.isolation_level
      ActiveSupport::IsolatedExecutionState.isolation_level = :thread
      example.run
    ensure
      ActiveSupport::IsolatedExecutionState.isolation_level = original
    end

    it_behaves_like 'propagates tenant into the Live stream'
    it_behaves_like 'keeps the tenant for queries after the first write'
  end

  context 'under :fiber isolation' do
    around do |example|
      original = ActiveSupport::IsolatedExecutionState.isolation_level
      ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
      example.run
    ensure
      ActiveSupport::IsolatedExecutionState.isolation_level = original
    end

    it_behaves_like 'propagates tenant into the Live stream'
    it_behaves_like 'keeps the tenant for queries after the first write'

    it '(negative control) reproduces the leak when the patch is bypassed' do
      # Temporarily replace the patch's #process with a pass-through. Rails'
      # native Live#process then runs unmirrored: share_with(Thread.current)
      # reads the empty Thread accessor under :fiber and the spawned thread
      # sees no tenant. Restores the patch's original #process in ensure.
      patch = Apartment::Patches::LiveTenantPropagation
      original_process = patch.instance_method(:process)
      patch.send(:define_method, :process) { |name| super(name) }

      begin
        header('Host', 'acme.example.com')
        get('/stream')
        data = stream_payload(last_response)

        # Bypassing the patch reproduces the original bug: queries inside the
        # streaming thread route to the default-tenant pool. The streamed
        # tenant identifier is not 'acme', AND user_count comes from the
        # default tenant's `users` table (created empty in the `before` block),
        # not from acme's three rows. Pinning user_count == 0 ties the
        # assertion to the actual connection-pool routing, not just the
        # symbolic Current.tenant value.
        expect(data['tenant']).not_to(eq('acme'))
        expect(data['user_count']).to(eq(0))
        # Canary: confirm the patch is still in the ancestor chain. If the
        # restore in `ensure` ever fails, subsequent integration examples
        # would silently exercise the unpatched path; this assertion fires
        # immediately if the module disappeared from the chain entirely.
        expect(ActionController::Live.include?(Apartment::Patches::LiveTenantPropagation)).to(be(true))
      ensure
        patch.send(:define_method, :process, original_process)
      end
    end
  end

  context 'with thread-pool reuse across requests under :fiber' do
    around do |example|
      original = ActiveSupport::IsolatedExecutionState.isolation_level
      ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
      example.run
    ensure
      ActiveSupport::IsolatedExecutionState.isolation_level = original
    end

    it 'does not leak tenant state between consecutive Live requests' do
      header 'Host', 'acme.example.com'
      get '/stream'
      acme_data = stream_payload(last_response)

      header 'Host', 'widgets.example.com'
      get '/stream'
      widgets_data = stream_payload(last_response)

      header 'Host', 'acme.example.com'
      get '/stream'
      acme_data_again = stream_payload(last_response)

      expect(acme_data['tenant']).to(eq('acme'))
      expect(acme_data['user_count']).to(eq(3))
      expect(widgets_data['tenant']).to(eq('widgets'))
      expect(widgets_data['user_count']).to(eq(1))
      expect(acme_data_again['tenant']).to(eq('acme'))
      expect(acme_data_again['user_count']).to(eq(3))
    end
  end
end
