# frozen_string_literal: true

# Reproduces, without booting a Rails::Application, what a booted Rails 8.1
# application wires around Active Job:
#
# - activejob's railtie, initializer "active_job.set_reloader_hook", wraps
#   ActiveJob::Base.execute in app.reloader.wrap;
# - activesupport's railtie, initializer "active_support.reset_execution_context",
#   pushes the execution context when the executor runs, and clears every
#   CurrentAttributes instance and pops the context when it completes;
# - activejob's railtie, initializer "active_job.enqueue_after_transaction_commit",
#   includes EnqueueAfterTransactionCommit once Active Record loads, without
#   which enqueue_after_transaction_commit never defers a job.
#
# Outside a Rails test case ExecutionContext.nestable is false, so the push
# discards the caller's CurrentAttributes instead of stacking them: this is the
# "no executor active" case (the inline and async adapters, a rake task, the
# block form of perform_enqueued_jobs). Wrapping the call in executor.wrap stands
# in for a backend such as Sidekiq or Solid Queue, which runs each job inside the
# application's executor, so the reloader wrap around execute is a no-op.
module ActiveJobSupport
  EXECUTOR = Class.new(ActiveSupport::Executor).tap do |executor|
    executor.to_run { ActiveSupport::ExecutionContext.push }
    executor.to_complete do
      ActiveSupport::CurrentAttributes.clear_all
      ActiveSupport::ExecutionContext.pop
    end
  end

  RELOADER = Class.new(ActiveSupport::Reloader).tap { |reloader| reloader.executor = EXECUTOR }

  class << self
    # Installs for the rest of the process: a prepended module cannot be
    # removed, so there is no teardown. Every in-process spec that loads Active
    # Job installs this; a spec that needs Active Job without the extension
    # boots a subprocess, as railtie_spec's job wiring examples do. The flag,
    # rather than checking ActiveJob::Base's ancestors, keeps an extension
    # prepended by something else from skipping the adapter and executor setup.
    def install!
      return if @installed

      @installed = true
      # Defines ActiveJob::Callbacks, used below; requiring 'active_job' only
      # autoloads Base. Its load hook then runs the on_load block at once.
      require('active_job/base')
      ActiveSupport.on_load(:active_job) do
        prepend(Apartment::Jobs::ActiveJobExtension)

        self.queue_adapter = :test
        self.logger = Logger.new(nil)
        job_base = self
        ActiveSupport.on_load(:active_record) { job_base.include(::ActiveJob::EnqueueAfterTransactionCommit) }
      end
      ::ActiveJob::Callbacks.singleton_class.set_callback(:execute, :around, prepend: true) do |_, inner|
        RELOADER.wrap { inner.call }
      end
    end

    def executor = EXECUTOR

    def enqueued_jobs
      ::ActiveJob::Base.queue_adapter.enqueued_jobs
    end
  end
end
