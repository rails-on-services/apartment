# frozen_string_literal: true

Apartment.configure do |config|
  # == Required ===========================================================

  # Tenant isolation strategy.
  #   :schema         - PostgreSQL schemas (one schema per tenant, single DB)
  #   :database_name  - Separate database per tenant (MySQL, PostgreSQL)
  config.tenant_strategy = :schema

  # Returns an array of tenant identifiers. Called at runtime by migrate,
  # create, seed, and other bulk operations.
  config.tenants_provider = -> { raise('TODO: replace with e.g. Account.pluck(:subdomain)') }

  # == Tenant Defaults =====================================================

  # The default tenant (used on boot and between requests).
  # config.default_tenant = 'public'

  # Strict tenant discipline. When false, Apartment::Tenant.switch(default_tenant)
  # raises — apps must use Tenant.reset (block-less) or Tenant.switch!(name) for
  # explicit re-entry into the default tenant. Catches accidental block-form
  # switches into the shared schema. Defaults to true for backward compatibility;
  # recommended for new PostgreSQL :schema apps that want strict semantics.
  # config.default_tenant_switch_allowed = false

  # Models that live in the shared/default schema (not per-tenant).
  # The recommended approach is to declare this in the model itself:
  #
  #   class Account < ApplicationRecord
  #     include Apartment::Model
  #     pin_tenant
  #   end
  #
  # Legacy alternative (deprecated in v4, removed in v5):
  # config.excluded_models = %w[Account]

  # == Connection Pool =====================================================

  # tenant_pool_size MUST be >= the peak number of threads/fibers in one process
  # that can touch the SAME tenant at once (e.g. a Sidekiq role's concurrency for a
  # same-tenant job fan-out); otherwise those threads block on connection checkout.
  # It is a lazy ceiling — connections are created on demand and idle pools reaped.
  # config.tenant_pool_size       = 5
  # config.pool_idle_timeout      = 300
  #
  # Bound how many tenant pools exist per process:
  # config.max_tenant_pools       = nil
  # ...or bound total tenant-pool CONNECTIONS (requires tenant_pool_size); the
  # admission controller derives the pool budget as floor(value / tenant_pool_size):
  # config.max_tenant_connections = nil
  #
  # config.max_total_connections  = nil # DEPRECATED: alias of max_tenant_pools; removed in v5

  # == Elevator (Request Tenant Detection) =================================

  # The Railtie auto-inserts the elevator after ActionDispatch::Callbacks.
  # For custom positioning, skip config.elevator and use
  # config.middleware.insert_before in config/application.rb instead.
  #
  # config.elevator = :subdomain
  # config.elevator_options = {}

  # == Logging ==============================================================

  # config.active_record_log = false  # Tag Rails logs with [tenant=name]
  # config.sql_query_tags    = false  # Add /* tenant='name' */ SQL comments

  # == Migrations ==========================================================

  # config.parallel_migration_threads = 0
  # config.schema_load_strategy       = nil  # :schema_rb or :sql
  # config.seed_after_create           = false
  # config.check_pending_migrations    = true

  # == Background Jobs ======================================================

  # Run every Active Job job in the tenant it was created in (replaces ros-apartment-activejob).
  # config.active_job_tenant_propagation = true

  # == RBAC & Roles =========================================================

  # config.ddl_role                = nil   # e.g. :db_manager - the role all tenant DDL runs on
  # config.tenant_privilege_policy = nil   # e.g. Apartment::Privileges.standard(grant_to: 'app_user')
  # config.environmentify_strategy = nil   # nil, :prepend, :append, or a callable

  # == PostgreSQL ===========================================================

  # config.configure_postgres do |pg|
  #   pg.persistent_schemas = %w[shared extensions]
  # end

  # == MySQL ================================================================

  # config.configure_mysql do |my|
  # end
end
