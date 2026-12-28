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

      it 'reads a payload without the key as the tenant it is deserialized in' do
        payload = created_in('acme').serialize.except('tenant')

        expect(ActiveJob::Base.deserialize(payload).serialize['tenant']).to(be_nil)
        expect(Apartment::Tenant.switch('globex') { ActiveJob::Base.deserialize(payload) }.serialize['tenant'])
          .to(eq('globex'))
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

      describe 'retries' do
        let(:retry_class) do
          stub_const('RetrySpecJob', Class.new(job_class) do
            retry_on RuntimeError, wait: 0, attempts: 2

            def perform
              super
              raise('first attempt fails') if executions == 1
            end
          end)
        end

        it 're-enqueues a retried job with its tenant' do
          ActiveJob::Base.execute(created_in('acme', retry_class).serialize)
          retried = ActiveJobSupport.enqueued_jobs.sole
          ActiveJob::Base.execute(retried)

          expect(retried['tenant']).to(eq('acme'))
          expect(seen).to(eq(%w[acme acme]))
        end

        # A payload without the key was queued before the extension: by
        # ros-apartment-sidekiq, whose server middleware has switched by the
        # time the backend's executor runs the job. The retry must carry that
        # tenant, or the extension would own it with nil and run it in none.
        it "re-enqueues a retry of a payload without 'tenant' with the tenant it ran in" do
          payload = retry_class.new.serialize.except('tenant')

          ActiveJobSupport.executor.wrap { Apartment::Tenant.switch('acme') { ActiveJob::Base.execute(payload) } }

          expect(ActiveJobSupport.enqueued_jobs.sole['tenant']).to(eq('acme'))
          expect(seen).to(eq(['acme']))
        end
      end

      # A resume re-enqueues the running instance (Continuable#resume_job calls
      # retry_job), so the captured tenant is serialized again with the cursor.
      it 'resumes an interrupted continuation in its tenant' do
        log = seen
        continuable_class = stub_const('ContinuableSpecJob', Class.new(job_class) do
          include ActiveJob::Continuable

          define_method(:perform) do
            step(:first) { log << [:first, Apartment::Current.tenant] }
            interrupt!(reason: :test) if resumptions.zero?
            step(:second) { log << [:second, Apartment::Current.tenant] }
          end
        end)

        ActiveJob::Base.execute(created_in('acme', continuable_class).serialize)
        resumed = ActiveJobSupport.enqueued_jobs.sole
        ActiveJob::Base.execute(resumed)

        expect(resumed).to(include('tenant' => 'acme', 'resumptions' => 0))
        expect(seen).to(eq([[:first, 'acme'], [:second, 'acme']]))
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

    # Outside an executor, Rails swaps the caller's Apartment::Current for a
    # fresh instance around the job and discards it afterwards
    # (ActiveJobSupport), so an inline execute would hand the caller back with
    # no tenant and none of the other three attributes.
    describe 'restoring the caller around execute' do
      def caller_state
        current = Apartment::Current
        { tenant: current.tenant, previous_tenant: current.previous_tenant,
          tenant_override: current.tenant_override, migrating: current.migrating }
      end

      # Runs the block as a caller in 'globex' that has set the other three
      # attributes, and returns that caller's state before and after the block.
      def as_caller
        Apartment::Tenant.switch('globex') do
          Apartment::Current.previous_tenant = 'initech'
          Apartment::Current.tenant_override = %w[x y]
          Apartment::Current.migrating = true
          before = caller_state
          yield
          [before, caller_state]
        end
      end

      def job_in(tenant)
        case tenant
        when nil then job_class.new
        when :default then Apartment::Tenant.with_default_tenant { job_class.new }
        else created_in(tenant)
        end
      end

      {
        'a job in another tenant' => 'acme',
        "a job in the caller's tenant" => 'globex',
        'a default job' => :default,
        'a nil job' => nil,
      }.each do |description, tenant|
        it "restores the caller after #{description}" do
          payload = job_in(tenant).serialize

          before, after = as_caller { ActiveJob::Base.execute(payload) }

          expect(after).to(eq(before))
        end
      end

      it 'restores the caller when the job raises' do
        failing_class = stub_const('FailingSpecJob', Class.new(job_class) do
          def perform = raise('job failed')
        end)
        payload = created_in('acme', failing_class).serialize

        before, after = as_caller do
          expect { ActiveJob::Base.execute(payload) }.to(raise_error(RuntimeError, 'job failed'))
        end

        expect(after).to(eq(before))
      end

      it 'restores tenant_override when the caller has no tenant' do
        payload = created_in('acme').serialize

        override = Apartment::Tenant.with_tenants('x', 'y') do
          ActiveJob::Base.execute(payload)
          Apartment::Current.tenant_override
        end

        expect(override).to(eq(%w[x y]))
      end

      it 'returns an inline outer job to its tenant after an inner inline job' do
        inner_payload = created_in('globex').serialize
        log = seen
        outer_class = stub_const('OuterSpecJob', Class.new(job_class) do
          define_method(:perform) do
            ActiveJob::Base.execute(inner_payload)
            log << Apartment::Current.tenant
          end
        end)

        ActiveJob::Base.execute(created_in('acme', outer_class).serialize)

        expect(seen).to(eq(%w[globex acme]))
      end

      describe 'with :switch callbacks' do
        let(:log) { [] }
        let(:callback_adapter_class) do
          stub_const('JobCallbackAdapter', Class.new(Apartment::Adapters::AbstractAdapter))
        end

        # Callbacks are instance_exec'd on the adapter, so they reach the log
        # through a local.
        before do
          entries = log
          Apartment.adapter = callback_adapter_class.new({})
          callback_adapter_class.set_callback(:switch, :before) { entries << [:before, Apartment::Current.tenant] }
          callback_adapter_class.set_callback(:switch, :after) { entries << [:after, Apartment::Current.tenant] }
        end

        # The stubbed class outlives the example among AbstractAdapter.descendants.
        after { callback_adapter_class.reset_callbacks(:switch) }

        # The fresh executor drops the caller's Current without a reset, so
        # nothing leaves 'globex' on the way in; the job enters and leaves
        # 'acme'; then the caller is re-entered, as a block switch's exit does.
        it "re-enters the caller's tenant through the :switch callbacks" do
          payload = created_in('acme').serialize

          during = Apartment::Tenant.switch('globex') do
            log.clear
            ActiveJob::Base.execute(payload)
            log.dup
          end

          expect(during).to(eq([[:before, nil], [:after, 'acme'], [:before, 'acme'], [:after, nil],
                                [:before, nil], [:after, 'globex']]))
        end

        # A backend runs the job inside the application's executor, so the
        # caller's Current survives and the job's own switch restores it. The
        # caller enters its tenant inside the wrap, as a backend's middleware
        # does, because the wrap's to_run clears Current too.
        it 'leaves the caller alone inside an executor' do
          payload = created_in('acme').serialize

          during = ActiveJobSupport.executor.wrap do
            Apartment::Tenant.switch('globex') do
              log.clear
              ActiveJob::Base.execute(payload)
              log.dup
            end
          end

          expect(seen).to(eq(['acme']))
          expect(during).to(eq([[:before, 'globex'], [:after, 'acme'], [:before, 'acme'], [:after, 'globex']]))
        end
      end
    end
  end
end
