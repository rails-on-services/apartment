# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'stringio'
require 'tmpdir'

begin
  require('rails/generators')
rescue LoadError
  # Rails generators not available (base Gemfile without Rails).
  # These specs only run under appraisal.
end

return unless defined?(Rails::Generators)

# Outside the rescue, so a missing generator file fails instead of skipping.
require_relative('../../../lib/generators/apartment/sidekiq/sidekiq_generator')

# The generated middleware is exercised by calling #call against a stubbed
# Sidekiq rather than the real gem: core never depends on Sidekiq, and what the
# file must get right is Apartment's side (the stamp, the switch rules, the
# defer test), plus registering through the API Sidekiq documents.
RSpec.describe(Apartment::SidekiqGenerator) do
  include FileUtils

  let(:destination) { Dir.mktmpdir }
  let(:shell_output) { StringIO.new }

  def initializer_path
    File.join(destination, 'config', 'initializers', 'apartment_sidekiq.rb')
  end

  # A shell whose stdout is shell_output, so the generator's messages can be
  # read without swapping $stdout.
  def generate
    out = shell_output
    shell = Class.new(Thor::Shell::Basic) { define_method(:stdout) { out } }.new
    described_class.start([], destination_root: destination, shell: shell)
  end

  def configure(strict: false, propagation: false)
    Apartment.configure do |config|
      config.tenant_strategy = :schema
      config.tenants_provider = -> { %w[acme globex] }
      config.default_tenant = 'public'
      config.default_tenant_switch_allowed = !strict
      config.active_job_tenant_propagation = propagation
    end
    Apartment.adapter = double('Adapter')
    Apartment::Current.reset
  end

  after { rm_rf(destination) }

  describe 'the generator' do
    it 'writes config/initializers/apartment_sidekiq.rb naming the ros-apartment version' do
      generate

      expect(File.read(initializer_path)).to(include("ros-apartment #{Apartment::VERSION}"))
    end

    it 'says to remove ros-apartment-sidekiq when it is bundled' do
      bundled = Gem.loaded_specs.merge('ros-apartment-sidekiq' => instance_double(Gem::Specification))
      allow(Gem).to(receive(:loaded_specs).and_return(bundled))

      generate

      expect(shell_output.string).to(include('Remove ros-apartment-sidekiq from your Gemfile'))
    end

    it 'says to remove the original apartment-sidekiq when it is bundled' do
      bundled = Gem.loaded_specs.merge('apartment-sidekiq' => instance_double(Gem::Specification))
      allow(Gem).to(receive(:loaded_specs).and_return(bundled))

      generate

      expect(shell_output.string).to(include('Remove apartment-sidekiq from your Gemfile'))
    end

    it 'says to remove a fork under another gem name that defines Apartment::Sidekiq' do
      stub_const('Apartment::Sidekiq', Module.new)

      generate

      expect(shell_output.string).to(include('Remove the gem that defines Apartment::Sidekiq from your Gemfile'))
    end

    it 'does not mention ros-apartment-sidekiq when it is not bundled' do
      generate

      expect(shell_output.string).not_to(include('ros-apartment-sidekiq'))
    end

    it 'says that re-running the generator applies a later template' do
      generate

      expect(shell_output.string).to(include('re-run `rails generate apartment:sidekiq`'))
    end
  end

  describe 'the generated file' do
    # Records each registration as [configure side, chain, operation, classes...].
    let(:registrations) { [] }
    let(:fake_sidekiq) do
      log = registrations
      chain_for = lambda do |side, kind|
        Object.new.tap do |chain|
          chain.define_singleton_method(:add) { |klass| log << [side, kind, :add, klass] }
          chain.define_singleton_method(:insert_before) { |old, klass| log << [side, kind, :insert_before, old, klass] }
        end
      end
      config_for = lambda do |side|
        Object.new.tap do |config|
          config.define_singleton_method(:client_middleware) { |&blk| blk.call(chain_for.call(side, :client)) }
          config.define_singleton_method(:server_middleware) { |&blk| blk.call(chain_for.call(side, :server)) }
        end
      end
      Module.new do
        const_set(:ServerMiddleware, Module.new)
        const_set(:ClientMiddleware, const_get(:ServerMiddleware))
        define_singleton_method(:configure_client) { |&blk| blk.call(config_for.call(:client)) }
        define_singleton_method(:configure_server) { |&blk| blk.call(config_for.call(:server)) }
      end
    end

    def load_initializer
      load(initializer_path)
    end

    def push(job, job_class: 'SomeJob')
      ApartmentSidekiq::ClientMiddleware.new.call(job_class, job, 'default', nil) { :pushed }
    end

    # Returns the tenant the job body saw.
    def run_job(job)
      seen = []
      ApartmentSidekiq::ServerMiddleware.new.call(Object.new, job, 'default') { seen << Apartment::Current.tenant }
      seen.fetch(0)
    end

    def active_job_payload(wrapper, args, apartment: 'acme')
      { 'class' => wrapper, 'wrapped' => 'SomeJob', 'args' => args, 'apartment' => apartment }
    end

    before do
      configure
      generate
      stub_const('Sidekiq', fake_sidekiq)
      # The generated file reopens this module, so what it defines goes away
      # with the stub after each example.
      stub_const('ApartmentSidekiq', Module.new)
      allow(Apartment::Tenant).to(receive(:switch).and_call_original)
    end

    describe 'registration' do
      it 'registers the client on both sides and the server with add' do
        load_initializer

        expected = [
          [:client, :client, :add, ApartmentSidekiq::ClientMiddleware],
          [:server, :client, :add, ApartmentSidekiq::ClientMiddleware],
          [:server, :server, :add, ApartmentSidekiq::ServerMiddleware],
        ]

        expect(registrations).to(eq(expected))
      end

      it 'registers the server before Sidekiq::Batch::Server when Sidekiq Pro defines it' do
        batch_server = stub_const('Sidekiq::Batch::Server', Class.new)

        load_initializer

        expect(registrations.last).to(eq([:server, :server, :insert_before, batch_server, ApartmentSidekiq::ServerMiddleware]))
      end

      it 'raises on load when ros-apartment-sidekiq is loaded, before registering anything' do
        stub_const('Apartment::Sidekiq', Module.new)

        expect { load_initializer }.to(raise_error(Apartment::ConfigurationError, /ros-apartment-sidekiq/))
        expect(registrations).to(be_empty)
      end
    end

    describe 'client middleware' do
      before { load_initializer }

      it 'stamps the tenant inside a switch and returns what the chain returns' do
        job = {}

        result = Apartment::Tenant.switch('acme') { push(job) }

        expect(job).to(eq('apartment' => 'acme'))
        expect(result).to(eq(:pushed))
      end

      it 'stamps a Symbol tenant as a String' do
        job = {}

        Apartment::Tenant.switch(:acme) { push(job) }

        expect(job['apartment']).to(eq('acme'))
      end

      it 'adds no key outside a tenant' do
        job = {}

        push(job)

        expect(job).not_to(have_key('apartment'))
      end

      it 'keeps an apartment key the job already carries' do
        job = { 'apartment' => 'globex' }

        Apartment::Tenant.switch('acme') { push(job) }

        expect(job['apartment']).to(eq('globex'))
      end

      # Rails can push an Active Job job after its tenant's switch has exited
      # (enqueue_after_transaction_commit), and a worker still on
      # ros-apartment-sidekiq reads only "apartment", so the stamp is the tenant
      # the job's payload captured when it was created.
      describe 'an Active Job job' do
        def active_job(wrapper: 'Sidekiq::ActiveJob::Wrapper', **payload)
          { 'class' => wrapper, 'args' => [{ 'job_class' => 'SomeJob' }.merge(payload.transform_keys(&:to_s))] }
        end

        [true, false].each do |propagation|
          it "stamps its payload's tenant, not the current one, with the setting #{propagation ? 'on' : 'off'}" do
            configure(propagation: propagation)
            job = active_job(tenant: 'acme')

            Apartment::Tenant.switch('globex') { push(job, job_class: job['class']) }

            expect(job['apartment']).to(eq('acme'))
          end
        end

        it 'stamps the captured tenant when pushed outside any tenant' do
          job = active_job(tenant: 'acme')

          push(job, job_class: job['class'])

          expect(job['apartment']).to(eq('acme'))
        end

        it "stamps the captured tenant under Rails' former wrapper name" do
          job = active_job(wrapper: 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper', tenant: 'acme')

          Apartment::Tenant.switch('globex') { push(job, job_class: job['class']) }

          expect(job['apartment']).to(eq('acme'))
        end

        it 'adds no key when its payload captured no tenant, though pushed inside one' do
          job = active_job(tenant: nil)

          Apartment::Tenant.switch('acme') { push(job, job_class: job['class']) }

          expect(job).not_to(have_key('apartment'))
        end

        it "stamps the current tenant when its payload has no 'tenant'" do
          job = active_job

          Apartment::Tenant.switch('acme') { push(job, job_class: job['class']) }

          expect(job['apartment']).to(eq('acme'))
        end
      end

      it "stamps a native job with the current tenant, though its first argument carries 'tenant'" do
        job = { 'class' => 'SomeJob', 'args' => [{ 'tenant' => 'globex' }] }

        Apartment::Tenant.switch('acme') { push(job) }

        expect(job['apartment']).to(eq('acme'))
      end
    end

    describe 'server middleware' do
      before { load_initializer }

      it 'runs a native job in its tenant' do
        expect(run_job('class' => 'SomeJob', 'apartment' => 'acme')).to(eq('acme'))
        expect(Apartment::Tenant).to(have_received(:switch).with('acme'))
      end

      it "runs a native job carrying the default tenant's name under strict mode without raising" do
        configure(strict: true)

        expect(run_job('class' => 'SomeJob', 'apartment' => 'public')).to(eq('public'))
      end

      it 'runs a native job without the key unchanged, with no switch' do
        expect(run_job('class' => 'SomeJob')).to(be_nil)
        expect(Apartment::Tenant).not_to(have_received(:switch))
      end

      it "treats a native job carrying 'wrapped' as native, even with a tenant key in its first argument" do
        configure(propagation: true)
        job = { 'class' => 'SomeJob', 'wrapped' => 'SomeJob', 'args' => [{ 'tenant' => 'globex' }] }

        expect(run_job(job.merge('apartment' => 'acme'))).to(eq('acme'))
      end

      context 'with active_job_tenant_propagation on' do
        before { configure(propagation: true) }

        it "leaves to the extension a Sidekiq::ActiveJob::Wrapper job whose payload carries 'tenant'" do
          expect(run_job(active_job_payload('Sidekiq::ActiveJob::Wrapper', [{ 'tenant' => 'acme' }]))).to(be_nil)
          expect(Apartment::Tenant).not_to(have_received(:switch))
        end

        it "leaves to the extension a job under Rails' former wrapper name" do
          job = active_job_payload('ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper', [{ 'tenant' => 'acme' }])

          expect(run_job(job)).to(be_nil)
          expect(Apartment::Tenant).not_to(have_received(:switch))
        end

        it "leaves to the extension a job whose payload carries 'tenant' => nil" do
          expect(run_job(active_job_payload('Sidekiq::ActiveJob::Wrapper', [{ 'tenant' => nil }]))).to(be_nil)
          expect(Apartment::Tenant).not_to(have_received(:switch))
        end

        it "switches an Active Job job queued by ros-apartment-sidekiq, whose payload has no 'tenant'" do
          job = active_job_payload('Sidekiq::ActiveJob::Wrapper', [{ 'job_class' => 'SomeJob' }])

          expect(run_job(job)).to(eq('acme'))
        end
      end

      it "switches an Active Job job on 'apartment' with the setting off, though its payload carries 'tenant'" do
        expect(run_job(active_job_payload('Sidekiq::ActiveJob::Wrapper', [{ 'tenant' => 'globex' }]))).to(eq('acme'))
      end
    end
  end
end
