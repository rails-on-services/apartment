# frozen_string_literal: true

module Apartment
  # Base error for all Apartment exceptions.
  class ApartmentError < StandardError; end

  # Raised when a tenant cannot be found.
  class TenantNotFound < ApartmentError
    attr_reader :tenant

    def initialize(tenant = nil)
      @tenant = tenant
      super(tenant ? "Tenant '#{tenant}' not found" : 'Tenant not found')
    end
  end

  # Raised when attempting to create a tenant that already exists.
  class TenantExists < ApartmentError
    attr_reader :tenant

    def initialize(tenant = nil)
      @tenant = tenant
      super(tenant ? "Tenant '#{tenant}' already exists" : 'Tenant already exists')
    end
  end

  # Raised when the requested database adapter is not found.
  class AdapterNotFound < ApartmentError; end

  # Raised on invalid configuration.
  class ConfigurationError < ApartmentError; end

  # Raised when the tenant connection pool is exhausted.
  class PoolExhausted < ApartmentError; end

  # Raised when admitting a new tenant pool would exceed the effective pool
  # budget (Config#effective_pool_budget) and no idle pool can be evicted to make
  # room, under the :raise overflow policy. Distinct from PoolExhausted (a single
  # pool's connections) — this is the process-wide pool-COUNT ceiling. The message
  # names the knobs that set it, never the deprecated max_total_connections: that
  # name is what made the budget look like a connection count in the first place.
  # See docs/designs/pool-connection-budget.md and pool-admission-control.md.
  class PoolCapacityReached < ApartmentError
    # +max_total+ is the effective POOL budget, not a connection count. The
    # reader keeps its name for compatibility with anything already rescuing this.
    attr_reader :max_total, :current

    alias pool_budget max_total

    def initialize(max_total: nil, current: nil)
      @max_total = max_total
      @current = current
      super(
        "Tenant pool capacity reached: #{current.inspect} tenant pools open, " \
        "the effective pool budget is #{max_total.inspect}, and no idle pool " \
        'could be evicted to admit another (all pinned, in use, or built in the ' \
        'last few seconds and not yet checked out). Raise ' \
        'max_tenant_pools, or raise max_tenant_connections (which derives the ' \
        'pool budget as max_tenant_connections / tenant_pool_size), reduce ' \
        'concurrent tenants, or set pool_overflow_policy to :evict_idle to ' \
        'allow soft overflow.'
      )
    end
  end

  # Raised when schema loading fails during tenant creation.
  class SchemaLoadError < ApartmentError; end

  # Raised when a pool-lifecycle API (e.g. {Apartment.reset_tenant_pools!})
  # is invoked while a tenant pool is pinned (+ConnectionPool#pin_connection!+).
  # Rails' transactional fixtures pin pools, and so can a test cleaner (a
  # DatabaseCleaner strategy that pins each writing pool); the guard reads the
  # pin, not who took it, so the message names both. Discarding a pinned pool
  # mid-test leaves the next example's fixture-setup snapshot without it; the
  # recreated pool has a fresh object identity that never enrols in the
  # rollback. Test-env-scoped; production callers are unaffected.
  #
  # See docs/testing.md for the consumer-facing opt-out recipe and
  # docs/designs/fixture-pool-lifecycle.md for the failure-class design.
  class FixtureLifecycleViolation < ApartmentError
    attr_reader :pool_key

    def initialize(pool_key = nil, message: nil)
      @pool_key = pool_key
      super(message || default_message)
    end

    private

    def default_message
      pool_clause = @pool_key ? "pool '#{@pool_key}'" : 'a tenant pool'
      "reset_tenant_pools! called while #{pool_clause} is pinned (by Rails' " \
        'transactional fixtures, or by a test cleaner that pins connections ' \
        "with pin_connection!). Discarding a pinned pool breaks the test's rollback, " \
        'so call reset_tenant_pools! after the pin is released: after the ' \
        "cleaner's clean step, or outside transactional fixtures " \
        '(use_transactional_tests = false, cleaning up by deletion). ' \
        'A pin left by an earlier example whose cleaner never ran its clean step ' \
        'is never released; fix that example instead. ' \
        'See docs/testing.md, "Pool lifecycle in tests".'
    end
  end

  # Raised in development when a tenant has pending migrations.
  class PendingMigrationError < ApartmentError
    attr_reader :tenant

    def initialize(tenant = nil)
      @tenant = tenant
      super(
        if tenant
          "Tenant '#{tenant}' has pending migrations. Run apartment:migrate to update."
        else
          'Tenant has pending migrations. Run apartment:migrate to update.'
        end
      )
    end
  end

  # Raised by Apartment::Tenant.require_tenant! when the effective tenant is the
  # default (or unset) — routed data must not land in the default keyspace.
  class TenantRequired < ApartmentError
    attr_reader :current

    def initialize(current = nil)
      @current = current
      super(
        'Expected an explicit, non-default tenant context, but the effective ' \
        "tenant is #{current.inspect}. Wrap the work in " \
        'Apartment::Tenant.switch(name) { ... } — routed data must not use the ' \
        'default keyspace.'
      )
    end
  end

  # Raised by Apartment::Tenant.require_default_tenant! when the effective tenant
  # is a real (non-default) tenant — pinned/global work must run in the default.
  class DefaultTenantRequired < ApartmentError
    attr_reader :current, :default

    def initialize(current = nil, default = nil)
      @current = current
      @default = default
      super(
        "Expected the default tenant #{default.inspect}, but the effective " \
        "tenant is #{current.inspect}. Wrap pinned/global work in " \
        'Apartment::Tenant.with_default_tenant { ... }.'
      )
    end
  end

  # Raised by Apartment::Tenant.require_default_tenant! and with_default_tenant
  # when no default_tenant is configured: a pinned keyspace needs an explicitly
  # named anchor, not nil.
  class DefaultTenantNotConfigured < ApartmentError
    def initialize(message = nil)
      super(
        message ||
          'require_default_tenant! needs a configured Apartment.config.default_tenant; ' \
          'none is set. A pinned keyspace requires an explicitly named default tenant.'
      )
    end
  end

  # Raised by Apartment::Tenant.switch, switch!, reset and with_default_tenant
  # when a :switch callback stops the change of tenant: it halts the chain (a
  # :before callback that throws :abort, an :around callback that does not
  # yield), or leaves another tenant current (an :after callback that calls
  # switch! or resets Apartment::Current). The caller's block does not run: it
  # would otherwise run under the wrong tenant. When a callback changed the
  # tenant, +current+ is the tenant it left in place and +changed?+ is true; the
  # previous tenant has been restored by the time this reaches the caller.
  class TenantSwitchHalted < ApartmentError
    NOT_CHANGED = Object.new.freeze
    private_constant :NOT_CHANGED

    attr_reader :tenant, :current

    def initialize(tenant = nil, current: NOT_CHANGED)
      @tenant = tenant
      @changed = !current.equal?(NOT_CHANGED)
      @current = @changed ? current : nil
      super(@changed ? changed_message : halted_message)
    end

    def changed?
      @changed
    end

    private

    def halted_message
      "A :switch callback halted the switch to tenant '#{@tenant}'; the tenant did not change."
    end

    def changed_message
      shown = @current.nil? ? 'no tenant' : "tenant '#{@current}'"
      "A :switch callback left #{shown} current instead of tenant '#{@tenant}'; the previous tenant was restored."
    end
  end
end
