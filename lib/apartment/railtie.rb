# frozen_string_literal: true

require 'rails'

module Apartment
  class Railtie < Rails::Railtie
    # After all initializers run: wire up Apartment if configured.
    config.after_initialize do |app|
      next unless Apartment.config

      # v4 requires fiber isolation for correct CurrentAttributes propagation.
      if Apartment::Railtie.thread_isolation_warning?(app)
        warn '[Apartment] WARNING: ActiveSupport isolation_level is :thread. ' \
             'Apartment v4 requires :fiber for correct CurrentAttributes propagation. ' \
             'Set config.active_support.isolation_level = :fiber in your application config.'
      end

      # Outside the NoDatabaseError rescue below: a boot without a database
      # (db:create, assets:precompile) must not skip either.
      Apartment::Railtie.check_job_companions!(Apartment.config)
      Apartment::Railtie.wire_active_job! if Apartment.config.active_job_tenant_propagation

      begin
        Apartment.activate!
        Apartment.activate_sql_query_tags!
        Apartment::Tenant.init

        # Apply schema dumper patch for Rails 8.1+ (public. prefix stripping)
        require('apartment/schema_dumper_patch')
        Apartment::SchemaDumperPatch.apply!
      rescue ActiveRecord::NoDatabaseError
        warn '[Apartment] Database not found during init — skipping. Run db:create first.'
      end

      Apartment::Railtie.deactivate_pool_reaper_in_test_env!
    end

    # Insert elevator middleware if configured.
    #
    # Ordered after :load_config_initializers so config/initializers/apartment.rb
    # (the conventional place for Apartment.configure) has already run — a plain
    # railtie initializer runs before it, when Apartment.config is still nil, and
    # would silently insert nothing. Kept before :build_middleware_stack so the
    # insertion lands while the stack is still mutable.
    initializer 'apartment.middleware',
                after: :load_config_initializers,
                before: :build_middleware_stack do |app|
      next unless Apartment.config&.elevator

      elevator_class = Apartment::Railtie.resolve_elevator_class(Apartment.config.elevator)
      opts = Apartment.config.elevator_options || {}

      if Apartment::Railtie.header_trust_warning?(elevator_class, opts)
        warn <<~WARNING
          [Apartment] WARNING: Header elevator with trusted: false.
          Header-based tenant resolution trusts the client to provide the correct tenant.
          Only use this when the header is injected by trusted infrastructure (CDN, reverse proxy)
          that strips client-supplied values.
        WARNING
      end

      Apartment::Railtie.insert_elevator_middleware(app.middleware, elevator_class, **opts)
    end

    # Map Apartment::TenantNotFound to a 404 so an unknown tenant renders the
    # application's own 404 page when no tenant_not_found_handler is configured.
    # rescue_responses has a non-nil default (:internal_server_error), so a
    # key? check — not ||= — is what skips an app's own explicit mapping.
    #
    # Rails main (post-rails/rails#57483) makes
    # ActionDispatch::ExceptionWrapper.rescue_responses Ractor-safe by freezing
    # the underlying hash and merging the engine config
    # config.action_dispatch.rescue_responses in during action_dispatch.configure.
    # Older Rails has a mutable hash and no engine-config merge. We do both:
    # contribute via engine config (picked up by Rails main + harmless on older
    # Rails) and mutate directly when the hash is still mutable (the
    # only path that works on Rails ≤ 8.1.x).
    initializer 'apartment.rescue_responses', before: 'action_dispatch.configure' do |app|
      require 'action_dispatch'

      # Rails main path: engine config merged + refrozen during action_dispatch.configure.
      app.config.action_dispatch.rescue_responses['Apartment::TenantNotFound'] = :not_found

      # Pre-rails-main path: mutate directly while the hash is still mutable.
      responses = ActionDispatch::ExceptionWrapper.rescue_responses
      unless responses.frozen? || responses.key?('Apartment::TenantNotFound')
        responses['Apartment::TenantNotFound'] = :not_found
      end
    end

    # Backport rails/rails#56902 ("Pass IsolatedExecutionState.context to
    # share_with") to released Rails versions where it has not landed. Prepend
    # Apartment::Patches::LiveTenantPropagation onto ActionController::Live so
    # the patch's process(name) override runs before Rails' own, mirroring
    # Fiber.current.active_support_execution_state onto Thread.current's
    # accessor for the duration of process — Rails' share_with(Thread.current)
    # then finds the right hash and shallow-dups it into the spawned thread's
    # root fiber. All CurrentAttributes propagate, not just apartment's tenant
    # — matching what share_with(context) does on rails main.
    #
    # The patch is a no-op under :thread isolation, and a (redundant, harmless)
    # no-op once #56902 reaches a stable Rails release apartment supports.
    #
    # See docs/designs/rails-boundary-tenancy.md.
    # Module#prepend does not retroactively update the ancestor chains of
    # classes that have already `include`d the target module — so this
    # initializer must run before any controller that includes
    # ActionController::Live is loaded. In normal Rails boot order that's
    # fine: controllers are autoloaded on first request, well after every
    # named initializer has run. A host that loads a Live-including
    # controller from inside config/initializers/*.rb (rare) would miss the
    # prepend; document and move on rather than chaining `before:` ordering
    # that creates a cycle with Rails' implicit declaration-order @after.
    initializer 'apartment.live_tenancy' do
      next unless defined?(ActionController::Base) # skip when action_controller is not in the dependency graph

      require 'action_controller/metal/live'
      require 'apartment/patches/live_tenant_propagation'
      next if ActionController::Live.include?(Apartment::Patches::LiveTenantPropagation)

      ActionController::Live.prepend(Apartment::Patches::LiveTenantPropagation)
    end

    # In test environments, clean up apartment's tenant pools before Rails'
    # fixture setup iterates shards. See docs/designs/v4-test-fixtures-compatibility.md.
    if Rails.env.test?
      ActiveSupport.on_load(:active_record_fixtures) do
        if Apartment.config&.test_fixture_cleanup
          require 'apartment/test_fixtures'
          prepend Apartment::TestFixtures
        end
      end
    end

    rake_tasks do
      load File.expand_path('tasks/v4.rake', __dir__)

      Apartment::Railtie.enhance_migrate_tasks!
    end

    # Run apartment:migrate after the primary database migrates: after
    # db:migrate, after db:migrate:NAME for the primary database, and after
    # db:prepare, which Rails' generated bin/docker-entrypoint and bin/setup call
    # and which migrates through DatabaseTasks.prepare_all without invoking
    # db:migrate. The pass runs even when db:prepare loaded a schema into a new
    # database instead of migrating, because it runs after the seeds, which may
    # have created tenants.
    #
    # Rails defines db:migrate:NAME only when the environment has more than one
    # database, so a single-database app has db:migrate alone and needs that
    # hook. The primary is the configuration named "primary" or, failing that,
    # the first one (Rails' own rule), so a database named anything else is
    # still found. Rake invokes apartment:migrate once per process, so running
    # both tasks migrates the tenants once. An app that loads the gem but never
    # calls Apartment.configure has no tenants to migrate.
    #
    # The names come from database.yml, as in Rails' databases.rake, which
    # defines db:migrate:NAME from the same source: rake_tasks blocks run before
    # the active_record.initialize_database initializer, so
    # ActiveRecord::Base.configurations is still empty here. Reading the YAML
    # makes no DB connection. Class method for testability.
    #
    # config.auto_migrate_tenants = false turns the tenant pass off, and
    # APARTMENT_AUTO_MIGRATE_TENANTS overrides the config for one run in either
    # direction; Apartment.auto_migrate_tenants? resolves the two. An explicit
    # apartment:migrate always runs. The prerequisite asks first, so a value the
    # variable cannot hold raises before the primary database migrates rather
    # than after.
    def self.enhance_migrate_tasks!
      task_names = ['db:migrate', primary_migrate_task_name, 'db:prepare'].compact
        .select { |name| Rake::Task.task_defined?(name) }
      return if task_names.empty?

      check = Rake::Task.define_task('apartment:check_auto_migrate_tenants') do
        Apartment.auto_migrate_tenants? if Apartment.config
      end

      task_names.each do |task_name|
        Rake::Task[task_name].enhance([check.name]) { migrate_tenants_after(task_name) }
      end
    end

    def self.migrate_tenants_after(task_name)
      return unless Apartment.config

      if (reason = tenant_pass_skip_reason(task_name))
        puts("[Apartment] #{task_name} did not migrate tenants #{reason}")
        return
      end

      Rake::Task['apartment:migrate'].invoke if Rake::Task.task_defined?('apartment:migrate')
    end

    # Why the hook after task_name leaves the tenants alone, or nil when it migrates them.
    def self.tenant_pass_skip_reason(task_name)
      migrate, source = Apartment.auto_migrate_tenants_setting
      return "(#{source}). Run apartment:migrate to migrate them." unless migrate

      version = ActiveRecord::Tasks::DatabaseTasks.target_version

      # Under db:prepare, VERSION runs only the one pending migration it names, and never reverts.
      # apartment:migrate VERSION moves the primary and every tenant to that version in either
      # direction, so no value passed on matches what db:prepare did, and VERSION=0 would revert
      # everything db:prepare left alone. Any non-empty value, a stray one included, skips the pass.
      if version && task_name == 'db:prepare'
        return "(VERSION=#{ENV.fetch('VERSION')}). Unset VERSION and run apartment:migrate to migrate them."
      end

      # VERSION=0 has just reverted the primary. Passing 0 on would revert the tenants through
      # tenants_provider, which usually reads a table that revert dropped; reading it as latest, as
      # this hook once did, migrated the primary straight back up.
      '(VERSION=0); they keep their current version.' if version&.zero?
    end
    private_class_method :tenant_pass_skip_reason

    def self.primary_migrate_task_name
      databases = ActiveRecord::Tasks::DatabaseTasks.setup_initial_database_yaml
      configs = ActiveRecord::DatabaseConfigurations.new(databases).configs_for(env_name: Rails.env)
      primary = configs.find { |c| c.name == 'primary' } || configs.first
      "db:migrate:#{primary.name}" if primary
    end

    # Insert elevator middleware after ActionDispatch::Callbacks.
    # In the full stack this places it just before Cookies/Session/Auth.
    # In API mode (where Cookies is absent), Callbacks is still present.
    # Class method for testability.
    def self.insert_elevator_middleware(middleware_stack, elevator_class, **)
      middleware_stack.insert_after(ActionDispatch::Callbacks, elevator_class, **)
    end

    # Whether the Header elevator trust warning should fire. Class method for testability.
    def self.header_trust_warning?(elevator_class, opts)
      # Module#<= returns nil (not false) for unrelated classes, so a bare
      # `&&` would let unrelated elevators slip through as nil — coerce via
      # an explicit guard so non-Header elevators report false.
      return false unless elevator_class <= Apartment::Elevators::Header

      !opts[:trusted]
    end

    # Whether the app runs ActiveSupport's execution state per thread, which
    # v4 warns about at boot. Rails applies
    # config.active_support.isolation_level in an after_initialize hook of its
    # own, which the active_support.isolation_level initializer registers after
    # this Railtie's (registered when the gem loads), so
    # IsolatedExecutionState.isolation_level still reads :thread here in an app
    # that set :fiber. The app's setting decides; the current level is the
    # fallback for an app that sets none, since Rails' hook then leaves the
    # level alone: :thread unless the app assigned IsolatedExecutionState
    # itself. Class method for testability.
    def self.thread_isolation_warning?(app)
      return false unless defined?(ActiveSupport::IsolatedExecutionState)

      level = app.config.active_support.isolation_level || ActiveSupport::IsolatedExecutionState.isolation_level
      level == :thread
    end

    # Prepends the extension to ActiveJob::Base, which prepends its class-level
    # half too (ActiveJobExtension.prepended). on_load runs the block at once
    # when Active Job has already loaded, else when it loads, so the order the
    # app requires things in does not matter, and an app without Active Job
    # never loads it. See docs/designs/job-tenant-propagation.md.
    def self.wire_active_job!
      ActiveSupport.on_load(:active_job) { prepend(Apartment::Jobs::ActiveJobExtension) }
    end

    # Boot checks for the two companion gems the 4.x replacements deprecate.
    # Raises only when ros-apartment-activejob is required and the setting is
    # on, because both would then switch every Active Job job; every other case
    # warns. "Required" is the companion's constant, since boot cannot see the
    # include in the app's job class; "bundled" is Gem.loaded_specs, which also
    # lists a gem declared require: false. Class method for testability.
    def self.check_job_companions!(config, loaded_specs: Gem.loaded_specs)
      activejob_required = defined?(::Apartment::ActiveJob)
      raise(ConfigurationError, ACTIVEJOB_CONFLICT) if activejob_required && config.active_job_tenant_propagation

      warn(ACTIVEJOB_DEPRECATION) if activejob_required || loaded_specs.key?('ros-apartment-activejob')
      sidekiq_companion = Apartment::Jobs.sidekiq_companion(loaded_specs)
      warn(format(SIDEKIQ_DEPRECATION, companion: sidekiq_companion)) if sidekiq_companion
      nil
    end

    ACTIVEJOB_CONFLICT =
      'ros-apartment-activejob is loaded and config.active_job_tenant_propagation is true, so both ' \
      'would switch every Active Job job. The setting replaces the gem, which is deprecated on ' \
      'ros-apartment 4.x (on 3.x keep using it): remove ros-apartment-activejob from the Gemfile.'
    ACTIVEJOB_DEPRECATION =
      '[Apartment] ros-apartment-activejob is deprecated on ros-apartment 4.x (on 3.x keep using it). ' \
      'Set config.active_job_tenant_propagation = true and remove the gem from the Gemfile.'
    SIDEKIQ_DEPRECATION =
      '[Apartment] %<companion>s is deprecated on ros-apartment 4.x (on 3.x keep using it). ' \
      'Run `rails generate apartment:sidekiq` and remove the gem from the Gemfile in the same deploy.'
    private_constant :ACTIVEJOB_CONFLICT, :ACTIVEJOB_DEPRECATION, :SIDEKIQ_DEPRECATION

    # In test environments the reaper is more liability than asset: suites
    # are short, tenant counts low, memory pressure absent, and an eviction
    # mid-example orphans transactional-fixture state. Stop the reaper that
    # Apartment.configure started; a suite that genuinely needs eviction
    # can call Apartment.pool_reaper.start explicitly. Emits :reaper_stopped
    # so an upgrading adopter notices the behavior change without combing
    # release notes.
    #
    # Opt out with `config.reap_in_test = true`: a deployment whose processes
    # can run under Rails.env.test? semantics (and must keep reaping) then needs
    # no boot guard around RAILS_ENV to avoid silently leaking connections.
    def self.deactivate_pool_reaper_in_test_env!
      return unless Rails.env.test?
      return if Apartment.config&.reap_in_test
      return unless Apartment.pool_reaper

      Apartment.pool_reaper.stop
      Apartment::Instrumentation.instrument(:reaper_stopped, reason: :test_env)
    end

    # Resolve an elevator symbol/string to its class. Class method for testability.
    # Accepts a Class directly (pass-through) or a symbol/string for lookup.
    def self.resolve_elevator_class(elevator)
      return elevator if elevator.is_a?(Class)

      class_name = "Apartment::Elevators::#{elevator.to_s.camelize}"
      require("apartment/elevators/#{elevator}")
      class_name.constantize
    rescue NameError, LoadError => e
      available = Dir[File.join(__dir__, 'elevators', '*.rb')]
        .filter_map { |f| File.basename(f, '.rb').then { |name| name unless name == 'generic' } }
      raise(Apartment::ConfigurationError,
            "Unknown elevator '#{elevator}': #{e.message}. " \
            "Available elevators: #{available.join(', ')}")
    end
  end
end
