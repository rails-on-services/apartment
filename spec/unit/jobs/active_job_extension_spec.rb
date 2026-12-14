# frozen_string_literal: true

require 'spec_helper'

# activejob is not a gemspec dependency, so the plain bundle skips this file.
# The unit CI job runs a Rails appraisal and sets ACTIVE_JOB_REQUIRED so a
# bundle that lost activejob fails instead of silently covering nothing.
active_job_loaded =
  begin
    require('active_job')
    require_relative('../../support/active_job_support')
    true
  rescue LoadError => e
    raise if ENV['ACTIVE_JOB_REQUIRED']

    warn "[active_job_extension_spec] skipping: #{e.message}"
    false
  end

if active_job_loaded
  RSpec.describe('Apartment::Jobs::ActiveJobExtension') do
    let(:mock_adapter) { double('Adapter') }
    # The tenant each perform saw, in order. Jobs are rebuilt from payloads, so
    # they reach the list through the closure rather than an instance.
    let(:seen) { [] }
    let(:job_class) do
      log = seen
      application_job = stub_const('ApplicationJob', Class.new(ActiveJob::Base)) # rubocop:disable Rails/ApplicationJob
      stub_const('SpecJob', Class.new(application_job) do
        define_method(:perform) { log << Apartment::Current.tenant }
      end)
    end

    def configure(strict: false)
      Apartment.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { %w[acme globex] }
        config.default_tenant = 'public'
        config.default_tenant_switch_allowed = !strict
      end
      Apartment.adapter = mock_adapter
    end

    def created_in(tenant, klass = job_class)
      Apartment::Tenant.switch(tenant) { klass.new }
    end

    before(:context) { ActiveJobSupport.install! }

    before do
      configure
      Apartment::Current.reset
      ActiveJobSupport.enqueued_jobs.clear
    end

    describe 'capture' do
      it 'captures the tenant current when the job is created' do
        expect(created_in('acme').serialize['tenant']).to(eq('acme'))
      end

      it 'writes the tenant key as nil outside any tenant' do
        expect(job_class.new.serialize).to(include('tenant' => nil))
      end

      it 'captures the default tenant inside with_default_tenant' do
        job = Apartment::Tenant.with_default_tenant { job_class.new }

        expect(job.serialize['tenant']).to(eq('public'))
      end

      it 'writes a Symbol tenant as a String' do
        expect(created_in(:acme).serialize['tenant']).to(eq('acme'))
      end

      it 'keeps the tenant through deserialize' do
        job = ActiveJob::Base.deserialize(created_in('acme').serialize)

        expect(job.serialize['tenant']).to(eq('acme'))
      end

      it 'reads a payload without the key as nil' do
        payload = created_in('acme').serialize.except('tenant')

        expect(ActiveJob::Base.deserialize(payload).serialize['tenant']).to(be_nil)
      end

      it 'captures at creation for perform_all_later' do
        jobs = Apartment::Tenant.switch('acme') { [job_class.new] }

        ActiveJob.perform_all_later(jobs)

        expect(ActiveJobSupport.enqueued_jobs.pluck('tenant')).to(eq(['acme']))
      end
    end

    describe 'running' do
      it 'runs in its tenant through execute outside an executor' do
        ActiveJob::Base.execute(created_in('acme').serialize)

        expect(seen).to(eq(['acme']))
      end

      it 'runs in its tenant when flushed' do
        payload = created_in('acme').serialize

        Apartment::Tenant.switch('globex') { ActiveJob::Base.deserialize(payload).perform_now }

        expect(seen).to(eq(['acme']))
      end

      it 'runs in its tenant inline from another tenant' do
        job = created_in('acme')

        Apartment::Tenant.switch('globex') do
          job.perform_now

          expect(Apartment::Current.tenant).to(eq('globex'))
        end
        expect(seen).to(eq(['acme']))
      end

      it 'runs a nil job with no tenant through execute' do
        payload = job_class.new.serialize

        Apartment::Tenant.switch('globex') { ActiveJob::Base.execute(payload) }

        expect(seen).to(eq([nil]))
      end

      it "runs a nil job inline in the caller's tenant" do
        job = job_class.new

        Apartment::Tenant.switch('globex') { job.perform_now }

        expect(seen).to(eq(['globex']))
      end

      it 'runs a default job through with_default_tenant' do
        job = Apartment::Tenant.with_default_tenant { job_class.new }
        allow(Apartment::Tenant).to(receive(:with_default_tenant).and_call_original)

        ActiveJob::Base.execute(job.serialize)

        expect(seen).to(eq(['public']))
        expect(Apartment::Tenant).to(have_received(:with_default_tenant))
      end

      it 'does not switch a job already in its tenant' do
        job = created_in('acme')

        Apartment::Tenant.switch('acme') do
          allow(Apartment::Tenant).to(receive(:switch).and_call_original)
          job.perform_now
        end

        expect(seen).to(eq(['acme']))
        expect(Apartment::Tenant).not_to(have_received(:switch))
      end

      it 'runs nil and default jobs under strict mode without raising' do
        nil_job = job_class.new
        default_job = Apartment::Tenant.with_default_tenant { job_class.new }
        configure(strict: true)

        ActiveJob::Base.execute(nil_job.serialize)
        ActiveJob::Base.execute(default_job.serialize)
        Apartment::Tenant.switch('acme') do
          nil_job.perform_now
          default_job.perform_now
        end

        expect(seen).to(eq([nil, 'public', 'acme', 'public']))
      end

      it 'runs a companion payload that names the default tenant under strict mode' do
        payload = job_class.new.serialize.merge('tenant' => 'public')
        configure(strict: true)

        ActiveJob::Base.execute(payload)

        expect(seen).to(eq(['public']))
      end

      it 'runs a companion payload that names a tenant' do
        ActiveJob::Base.execute(job_class.new.serialize.merge('tenant' => 'acme'))

        expect(seen).to(eq(['acme']))
      end

      it 're-enqueues a retried job with its tenant' do
        retry_class = stub_const('RetrySpecJob', Class.new(job_class) do
          retry_on RuntimeError, wait: 0, attempts: 2

          def perform
            super
            raise('first attempt fails') if executions == 1
          end
        end)

        ActiveJob::Base.execute(created_in('acme', retry_class).serialize)
        retried = ActiveJobSupport.enqueued_jobs.sole
        ActiveJob::Base.execute(retried)

        expect(retried['tenant']).to(eq('acme'))
        expect(seen).to(eq(%w[acme acme]))
      end

      it 'does not leave its tenant behind when the job raises' do
        failing_class = stub_const('FailingSpecJob', Class.new(job_class) do
          def perform = raise('job failed')
        end)

        expect { ActiveJob::Base.execute(created_in('acme', failing_class).serialize) }
          .to(raise_error(RuntimeError, 'job failed'))
        expect(Apartment::Current.tenant).to(be_nil)
      end
    end
  end
end
