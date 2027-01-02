# frozen_string_literal: true

require_relative 'errors'
require_relative 'configs/postgresql_config'
require_relative 'configs/mysql_config'

module Apartment
  # Configuration object for Apartment v4.
  # Created via Apartment.configure block; validated after the block yields.
  class Config # rubocop:disable Metrics/ClassLength
    VALID_STRATEGIES = %i[schema database_name shard database_config].freeze
    VALID_ENVIRONMENTIFY_STRATEGIES = [nil, :prepend, :append].freeze

    attr_reader :tenant_strategy, :postgres_config, :mysql_config,
                :environmentify_strategy, :excluded_models

    attr_accessor :tenants_provider, :default_tenant,
                  :default_tenant_switch_allowed,
                  :tenant_pool_size, :pool_idle_timeout, :reaper_interval,
                  :max_total_connections, :max_tenant_pools, :max_tenant_connections,
                  :pool_overflow_policy,
                  :seed_after_create, :seed_data_file,
                  :schema_load_strategy, :schema_file,
                  :parallel_migration_threads,
                  :elevator, :elevator_options,
                  :tenant_not_found_handler, :tenant_validator,
                  :active_record_log, :sql_query_tags,
                  :shard_key_prefix,
                  :ddl_role, :tenant_privilege_policy, :schema_cache_per_tenant, :check_pending_migrations,
                  :auto_migrate_tenants,
                  :force_separate_pinned_pool, :test_fixture_cleanup, :reap_in_test,
                  :heal_tainted_connections, :active_job_tenant_propagation

    def initialize # rubocop:disable Metrics/AbcSize
      @tenant_strategy = nil
      @tenants_provider = nil
      @default_tenant = nil
      @default_tenant_switch_allowed = true
      @excluded_models = []
      @tenant_pool_size = nil
      @pool_idle_timeout = 300
      @reaper_interval = nil
      @max_total_connections = nil
      @max_tenant_pools = nil
      @max_tenant_connections = nil
      @pool_overflow_policy = :evict_idle
      @seed_after_create = false
      @seed_data_file = nil
      @schema_load_strategy = nil
      @schema_file = nil
      @parallel_migration_threads = 0
      @environmentify_strategy = nil
      @elevator = nil
      @elevator_options = {}
      @tenant_not_found_handler = nil
      @tenant_validator = nil
      @active_record_log = false
      @sql_query_tags = false
      @postgres_config = nil
      @mysql_config = nil
      @shard_key_prefix = 'apartment'
      @ddl_role = nil
      @tenant_privilege_policy = nil
      @schema_cache_per_tenant = false
      @check_pending_migrations = true
      # Run apartment:migrate after db:migrate, the primary database's db:migrate:NAME, and db:prepare.
      # APARTMENT_AUTO_MIGRATE_TENANTS overrides it for one run. See Railtie.enhance_migrate_tasks!.
      @auto_migrate_tenants = true
      @force_separate_pinned_pool = false
      @reap_in_test = false
      # Reset a tenant connection left in an aborted transaction when it is checked
      # back into its pool. On by default: without it the poisoned connection is
      # served to the next caller, and under pool-per-tenant that connection is the
      # tenant's ONLY connection, so the tenant is dead on that worker until the
      # process restarts. ActiveRecord's active? cannot detect the state.
      # PostgreSQL-only in effect. See docs/designs/transaction-taint-detection.md.
      @heal_tainted_connections = true
      @test_fixture_cleanup = true
      # Run each Active Job job in the tenant it was created in. Off by default:
      # it changes every job an app runs, mail and Active Storage included. See
      # docs/designs/job-tenant-propagation.md and Railtie.wire_active_job!.
      @active_job_tenant_propagation = false
    end

    def excluded_models=(list)
      unless list.empty?
        warn '[Apartment] DEPRECATION: config.excluded_models is deprecated and will be ' \
             "removed in v5. Use `include Apartment::Model` and `pin_tenant` in each model instead.\n" \
             'For third-party gem models, use config.excluded_models as a transitional escape hatch.'
      end
      @excluded_models = list
    end

    def tenant_strategy=(strategy)
      unless VALID_STRATEGIES.include?(strategy)
        raise(ConfigurationError, "Invalid tenant_strategy: #{strategy.inspect}. " \
                                  "Must be one of: #{VALID_STRATEGIES.join(', ')}")
      end

      @tenant_strategy = strategy
    end

    def environmentify_strategy=(strategy)
      unless VALID_ENVIRONMENTIFY_STRATEGIES.include?(strategy) || strategy.respond_to?(:call)
        raise(ConfigurationError, "Invalid environmentify_strategy: #{strategy.inspect}. " \
                                  'Must be nil, :prepend, :append, or a callable')
      end

      @environmentify_strategy = strategy
    end

    # Configure PostgreSQL-specific options via block.
    def configure_postgres
      @postgres_config = Configs::PostgresqlConfig.new
      yield(@postgres_config) if block_given?
      @postgres_config
    end

    # Configure MySQL-specific options via block.
    def configure_mysql
      @mysql_config = Configs::MysqlConfig.new
      yield(@mysql_config) if block_given?
      @mysql_config
    end

    # Deep-freeze the config after validation to prevent post-boot mutation.
    # Freezes mutable collections and sub-configs, then freezes self.
    def freeze!
      @excluded_models.freeze
      @elevator_options.freeze
      @postgres_config&.freeze!
      @mysql_config&.freeze!
      # schema_file is a simple string, no deep freeze needed
      freeze
    end

    # Apply derived defaults that depend on user-set values. Runs after the
    # configure block yields and before validate!, so validate! stays read-only.
    def apply_defaults!
      # PostgreSQL's default schema is 'public'; avoid forcing every user to set it.
      @default_tenant ||= 'public' if @tenant_strategy == :schema
      # Reap on the idle-timeout cadence unless an explicit interval decouples
      # the two (reap more often without shrinking the idle window).
      @reaper_interval = @pool_idle_timeout if @reaper_interval.nil?

      # max_total_connections is deprecated: the name said "connections" but it
      # always capped tenant-pool COUNT. Alias it to its true meaning without
      # changing behavior. Only fill when max_tenant_pools was not set explicitly,
      # so validate!'s both-set guard can still catch a genuine double-spec.
      return unless @max_total_connections

      warn '[Apartment] DEPRECATION: config.max_total_connections is deprecated and will be ' \
           'removed in v5. It caps tenant-pool COUNT, not connections; rename it to ' \
           'max_tenant_pools. For a true connection ceiling, set max_tenant_connections.'
      @max_tenant_pools = @max_total_connections if @max_tenant_pools.nil?
    end

    # Validate configuration completeness and consistency.
    # Raises ConfigurationError on invalid state.
    def validate! # rubocop:disable Metrics/AbcSize
      raise(ConfigurationError, 'tenant_strategy is required') unless @tenant_strategy

      if @default_tenant.is_a?(String) && @default_tenant.strip.empty?
        raise(ConfigurationError, 'default_tenant cannot be an empty string')
      end

      unless [true, false].include?(@default_tenant_switch_allowed)
        raise(ConfigurationError,
              'default_tenant_switch_allowed must be true or false, got: ' \
              "#{@default_tenant_switch_allowed.inspect}")
      end

      unless @tenants_provider.respond_to?(:call)
        raise(ConfigurationError, 'tenants_provider must be a callable (e.g., -> { Tenant.pluck(:name) })')
      end

      if @postgres_config && @mysql_config
        raise(ConfigurationError, 'Cannot configure both Postgres and MySQL at the same time')
      end

      @postgres_config&.validate!

      if @tenant_pool_size && (!@tenant_pool_size.is_a?(Integer) || @tenant_pool_size < 1)
        raise(ConfigurationError,
              "tenant_pool_size must be a positive integer or nil, got: #{@tenant_pool_size.inspect}")
      end

      unless @pool_idle_timeout.is_a?(Numeric) && @pool_idle_timeout.positive?
        raise(ConfigurationError, "pool_idle_timeout must be a positive number, got: #{@pool_idle_timeout.inspect}")
      end

      # nil is valid pre-apply_defaults! (it derives from pool_idle_timeout); a
      # set value must be a positive number.
      if @reaper_interval && (!@reaper_interval.is_a?(Numeric) || !@reaper_interval.positive?)
        raise(ConfigurationError, "reaper_interval must be a positive number or nil, got: #{@reaper_interval.inspect}")
      end

      if @max_total_connections && (!@max_total_connections.is_a?(Integer) || @max_total_connections < 1)
        raise(ConfigurationError,
              "max_total_connections must be a positive integer or nil, got: #{@max_total_connections.inspect}")
      end

      if @max_tenant_pools && (!@max_tenant_pools.is_a?(Integer) || @max_tenant_pools < 1)
        raise(ConfigurationError,
              "max_tenant_pools must be a positive integer or nil, got: #{@max_tenant_pools.inspect}")
      end

      if @max_total_connections && @max_tenant_pools && @max_total_connections != @max_tenant_pools
        raise(ConfigurationError,
              'max_total_connections and max_tenant_pools are the same setting under two names; ' \
              "set only one. Got max_total_connections=#{@max_total_connections}, " \
              "max_tenant_pools=#{@max_tenant_pools}")
      end

      if @max_tenant_connections && (!@max_tenant_connections.is_a?(Integer) || @max_tenant_connections < 1)
        raise(ConfigurationError,
              "max_tenant_connections must be a positive integer or nil, got: #{@max_tenant_connections.inspect}")
      end

      if @max_tenant_connections && @tenant_pool_size.nil?
        raise(ConfigurationError,
              'max_tenant_connections requires tenant_pool_size to be set (the pool budget is ' \
              'derived as max_tenant_connections / tenant_pool_size)')
      end

      if @max_tenant_connections && @tenant_pool_size && @max_tenant_connections < @tenant_pool_size
        raise(ConfigurationError,
              "max_tenant_connections (#{@max_tenant_connections}) must be >= tenant_pool_size " \
              "(#{@tenant_pool_size}); it cannot fit a single tenant pool")
      end

      unless %i[evict_idle raise].include?(@pool_overflow_policy)
        raise(ConfigurationError,
              'pool_overflow_policy must be :evict_idle or :raise, ' \
              "got: #{@pool_overflow_policy.inspect}")
      end

      unless [nil, :schema_rb, :sql].include?(@schema_load_strategy)
        raise(ConfigurationError, "Invalid schema_load_strategy: #{@schema_load_strategy.inspect}. " \
                                  'Must be nil, :schema_rb, or :sql')
      end

      if @ddl_role && !@ddl_role.is_a?(Symbol)
        raise(ConfigurationError, "ddl_role must be nil or a Symbol, got: #{@ddl_role.inspect}")
      end

      if @tenant_privilege_policy && !@tenant_privilege_policy.respond_to?(:call)
        raise(ConfigurationError,
              'tenant_privilege_policy must be nil or a callable, ' \
              "got: #{@tenant_privilege_policy.inspect}")
      end

      unless [true, false].include?(@schema_cache_per_tenant)
        raise(ConfigurationError,
              "schema_cache_per_tenant must be true or false, got: #{@schema_cache_per_tenant.inspect}")
      end

      unless [true, false].include?(@check_pending_migrations)
        raise(ConfigurationError,
              "check_pending_migrations must be true or false, got: #{@check_pending_migrations.inspect}")
      end

      unless [true, false].include?(@auto_migrate_tenants)
        raise(ConfigurationError,
              "auto_migrate_tenants must be true or false, got: #{@auto_migrate_tenants.inspect}")
      end

      unless [true, false].include?(@force_separate_pinned_pool)
        raise(ConfigurationError,
              "force_separate_pinned_pool must be true or false, got: #{@force_separate_pinned_pool.inspect}")
      end

      unless [true, false].include?(@test_fixture_cleanup)
        raise(ConfigurationError,
              "test_fixture_cleanup must be true or false, got: #{@test_fixture_cleanup.inspect}")
      end

      unless [true, false].include?(@reap_in_test)
        raise(ConfigurationError,
              "reap_in_test must be true or false, got: #{@reap_in_test.inspect}")
      end

      unless [true, false].include?(@active_job_tenant_propagation)
        raise(ConfigurationError,
              'active_job_tenant_propagation must be true or false, ' \
              "got: #{@active_job_tenant_propagation.inspect}")
      end

      unless [true, false].include?(@heal_tainted_connections)
        raise(ConfigurationError,
              'heal_tainted_connections must be true or false, ' \
              "got: #{@heal_tainted_connections.inspect}")
      end

      unless @tenant_validator.nil? || @tenant_validator == false || @tenant_validator.respond_to?(:call)
        raise(ConfigurationError,
              'tenant_validator must be nil, false, or a callable, ' \
              "got: #{@tenant_validator.inspect}")
      end

      if @tenant_not_found_handler && !@tenant_not_found_handler.respond_to?(:call)
        raise(ConfigurationError,
              'tenant_not_found_handler must be nil or a callable, ' \
              "got: #{@tenant_not_found_handler.inspect}")
      end

      return if @shard_key_prefix.is_a?(String) && @shard_key_prefix.match?(/\A[a-z_][a-z0-9_]*\z/)

      raise(ConfigurationError,
            'shard_key_prefix must be a lowercase string matching /[a-z_][a-z0-9_]*/, ' \
            "got: #{@shard_key_prefix.inspect}")
    end

    # Returns the current Rails environment name, falling back to env vars and a safe default.
    def rails_env_name
      (Rails.env if defined?(Rails.env)) || ENV['RAILS_ENV'] || ENV['RACK_ENV'] || 'default_env'
    end

    # The pool-count bound the admission controller enforces: the stricter of the
    # explicit pool cap (max_tenant_pools) and the pool budget derived from the
    # connection ceiling (max_tenant_connections / tenant_pool_size, floored).
    # Returns nil (uncapped) when neither knob is set. Relies on a global
    # tenant_pool_size, so tenant-pool connections <= budget * tenant_pool_size.
    def effective_pool_budget
      derived = @max_tenant_connections && @tenant_pool_size ? @max_tenant_connections / @tenant_pool_size : nil
      [@max_tenant_pools, derived].compact.min
    end
  end
end
