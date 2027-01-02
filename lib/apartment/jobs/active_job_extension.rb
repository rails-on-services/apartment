# frozen_string_literal: true

module Apartment
  module Jobs
    # Runs each Active Job job in the tenant that was current when the job was
    # created. Prepended to ActiveJob::Base by the Railtie when
    # config.active_job_tenant_propagation is true. See
    # docs/designs/job-tenant-propagation.md.
    #
    # activejob is not a dependency of this gem, so nothing here names an Active
    # Job constant at load: a host app with eager loading and no Active Job still
    # loads this file. ros-apartment-activejob defines Apartment::ActiveJob,
    # which is why this module lives under a different name.
    module ActiveJobExtension
      # ActiveJob::Base.execute is how every backend, and the inline, async, and
      # test adapters, run a job. It restores the caller rather than switching:
      # the tenant a job runs in is always perform_now's. Outside an executor
      # (the inline and async adapters, the block form of perform_enqueued_jobs,
      # a rake task) Rails runs the job in a fresh execution context, which
      # discards the caller's Apartment::Current without a reset, so the caller
      # would come back with no tenant and none of the other three attributes.
      # Inside a backend's executor nothing was discarded and the restore does
      # nothing.
      module ClassMethods
        def execute(job_data)
          snapshot = Apartment::Tenant.capture_current
          begin
            super
          ensure
            Apartment::Tenant.restore_current(snapshot)
          end
        end
      end

      # execute is a class method, so it needs the singleton class; prepending
      # here keeps both halves in the one on_load block that installs this.
      def self.prepended(base)
        super
        base.singleton_class.prepend(ClassMethods)
      end

      # Capture now rather than at enqueue: Rails can push the job later, when
      # the surrounding transaction commits (enqueue_after_transaction_commit,
      # perform_all_later), by which time the caller may have left the tenant.
      # The raw attribute keeps "no tenant entered" (nil) apart from the default
      # tenant, so a job created outside any tenant never block-switches into the
      # default one, which strict mode forbids.
      def initialize(...)
        super
        @apartment_tenant = Apartment::Current.tenant&.to_s
      end

      # The key is ros-apartment-activejob's, so payloads it wrote still load. It
      # is written even when nil: the generated Sidekiq middleware reads its
      # presence as "this extension owns the job".
      def serialize
        super.merge('tenant' => @apartment_tenant)
      end

      # A payload without the key was queued before the extension ran, so the
      # job keeps what initialize captured: the tenant the backend is running
      # it in, which ros-apartment-sidekiq's middleware has already switched to
      # for its jobs, and none elsewhere. perform_now then has nothing to
      # switch, and a retry carries that tenant in the key.
      def deserialize(job_data)
        super
        @apartment_tenant = job_data['tenant'] if job_data.key?('tenant')
      end

      # perform_now runs after Rails has started the executor and before it
      # loads the job's arguments, so GlobalID arguments load from the job's
      # tenant; an around_perform callback would be too late.
      #
      # A job that captured no tenant runs in whatever context is ambient: none
      # under a backend, the caller's for an inline perform_now. Code that builds
      # one job and runs it in each tenant means the caller's.
      def perform_now
        tenant = @apartment_tenant
        return super if tenant.nil?
        return Apartment::Tenant.with_default_tenant { super } if tenant.to_s == Apartment::Tenant.default_tenant.to_s
        return super if tenant.to_s == Apartment::Current.tenant.to_s

        Apartment::Tenant.switch(tenant) { super }
      end
    end
  end
end
