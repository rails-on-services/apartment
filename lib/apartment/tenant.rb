# frozen_string_literal: true

module Apartment
  module Tenant # rubocop:disable Metrics/ModuleLength
    # IsolatedExecutionState key set while a reset of Current runs the leave
    # callbacks (see leave_tenant_on_reset).
    LEAVING_ON_RESET = :apartment_leaving_tenant_on_reset

    class << self # rubocop:disable Metrics/ClassLength
      # Switch to a tenant for the duration of the block.
      # Guaranteed cleanup via ensure — tenant context is always restored.
      #
      # Note: previous_tenant reflects only the immediately preceding tenant
      # for the current switch scope. It is not stacked across nesting levels —
      # after an inner switch completes, previous_tenant resets to nil.
      def switch(tenant, &block)
        raise(ArgumentError, 'Apartment::Tenant.switch requires a block') unless block

        result, release = switch_and_hold(tenant, &block)
        release.call
        result
      end

      # Like #switch, except the tenant outlives the block: it stays entered,
      # and the tenant=… log tag stays pushed, until the returned release
      # callable runs. Entering runs the adapter's :switch callbacks before the
      # block, as #switch does; leaving runs them when release is called. If the
      # block raises, the previous tenant is restored and the tag removed before
      # the error propagates. This is for a scope that ends in a callback rather
      # than a block return: the elevator holds a request's tenant until Rack
      # closes the response body, because a streamed body runs after the
      # middleware stack has returned. Application code uses #switch, and
      # customizes switching with :switch callbacks.
      #
      # @api private
      # @return [Array(Object, Proc)] the block's value, and the callable that
      #   restores the previous tenant. Call it once, on the same thread or fiber.
      def switch_and_hold(tenant, &block)
        raise(ArgumentError, 'Apartment::Tenant.switch_and_hold requires a block') unless block

        guard_default_tenant_switch!(tenant)

        previous = Current.tenant
        callbacks = switch_callbacks?
        entered = false
        pop_log_tag = nil
        # The tag nests inside the callbacks: pushed once the tenant is entered,
        # popped before the leave callbacks run. The restore sits in an ensure so
        # a raising pop cannot leave the tenant entered; restore_tenant puts the
        # previous tenant back even when a leave callback raises.
        release = lambda do
          pop_log_tag&.call
        ensure
          restore_tenant(previous, callbacks: callbacks && entered)
        end
        returned = false
        begin
          run_switch_callbacks(callbacks) do
            Current.tenant = tenant
            Current.previous_tenant = previous
            entered = true
          end
          ensure_entered!(entered, tenant)
          pop_log_tag = push_tenant_log_tag(tenant)
          result = yield
          returned = true
        ensure
          release.call unless returned
        end
        [result, release]
      end

      # The four Apartment::Current attributes, for #restore_current. Active
      # Job's inline execute brackets a job with the pair: outside an executor,
      # Rails runs the job in a fresh execution context and discards it
      # afterwards, which hands the caller back a Current with nothing set.
      #
      # @api private
      # @return [Hash{Symbol => Object}]
      def capture_current
        { tenant: Current.tenant, previous_tenant: Current.previous_tenant,
          tenant_override: Current.tenant_override, migrating: Current.migrating }
      end

      # Puts back what #capture_current returned. A changed tenant is re-entered
      # inside the :switch callbacks, as a block switch's exit does, so state a
      # callback sets on entering a tenant (a Time.zone, a log context) matches
      # the caller again; the assignment repeats in an ensure so a raising
      # callback cannot leave the wrong tenant current. When the tenant is
      # unchanged, the four are assigned without callbacks, which puts back any
      # of the other three that changed.
      #
      # @api private
      # @return [nil]
      def restore_current(snapshot)
        return assign_current(snapshot) if Current.tenant.to_s == snapshot[:tenant].to_s

        begin
          run_switch_callbacks(switch_callbacks?) { assign_current(snapshot) }
        ensure
          assign_current(snapshot)
        end
        nil
      end

      # Direct switch without block. Discouraged — prefer switch with block.
      #
      # When an :after callback leaves another tenant current, the previous
      # tenant is put back, running the leave callbacks as a block's exit does
      # so context the entry callbacks loaded is cleared, and
      # TenantSwitchHalted is raised.
      def switch!(tenant)
        previous = Current.tenant
        previous_tenant = Current.previous_tenant
        callbacks = switch_callbacks?
        entered = false
        run_switch_callbacks(callbacks) do
          Current.previous_tenant = previous
          Current.tenant = tenant
          entered = true
        end
        begin
          ensure_entered!(entered, tenant)
        rescue TenantSwitchHalted
          restore_tenant(previous, callbacks: callbacks, previous_tenant: previous_tenant) if entered
          raise
        end
      end

      # Current tenant name.
      def current
        Current.tenant || default_tenant
      end

      # The configured default tenant name (nil if Apartment is not configured).
      # v4 relocated this value to Apartment.config.default_tenant; this reader
      # restores the v3 Apartment::Tenant.default_tenant accessor so consumers
      # that read the default tenant need not branch on the apartment version.
      def default_tenant
        Apartment.config&.default_tenant
      end

      # Whether +name+ is a tenant this process knows: the default tenant, or a
      # name Apartment.tenant_validator accepts. This is the elevator's check, so
      # jobs, rake tasks, and console code apply the same rule as requests. It
      # answers from config.tenants_provider (the built-in validator's semantics
      # are in docs/upgrading-to-v4.md), so true means "in the tenant list", not
      # "the schema or database exists". The default tenant is exempt because
      # tenants_provider need not list it. False when Apartment is not configured
      # (there is no list to be in), and for a blank name: blank means invalid, not
      # the default tenant, so code that passes nil for the default should pass
      # Tenant.default_tenant instead. A custom validator receives +name+ as given,
      # as it did from the elevator (HostHash can return a Symbol); only the blank
      # and default checks compare strings. Always true or false, whatever the
      # validator returns.
      #
      #   raise(Apartment::TenantNotFound, name) unless Apartment::Tenant.valid?(name)
      def valid?(name)
        key = name.to_s
        return false if key.empty?

        config = Apartment.config
        return false unless config
        return true if key == config.default_tenant.to_s

        Apartment.tenant_validator.call(name) ? true : false
      end

      # Reset to default tenant.
      def reset
        switch!(default_tenant)
      end

      # Predicate: was a tenant explicitly entered? (Explicitness axis.)
      # Reads Current.tenant directly (not Tenant.current) so it does NOT
      # consider the default_tenant fallback. Use this when "did this code
      # explicitly enter a tenant?" matters more than "what tenant is
      # effectively active?" — typically test setup and assertion code.
      #
      # Note: after Tenant.reset, tenant_switched? returns true. reset enters the
      # default tenant via switch!, which is an explicit entry.
      def tenant_switched?
        !Current.tenant.nil?
      end

      # Raise if no tenant has been explicitly entered. (Explicitness axis.)
      # Test-time discipline for suites that want to fail loudly when ambient
      # writes would land in the default tenant. No-op when a tenant is active.
      def assert_tenant_switched!(message: nil)
        return if tenant_switched?

        raise(Apartment::ApartmentError,
              message ||
              'Expected an explicit tenant context, but Apartment::Current.tenant is nil. ' \
              'Wrap the call in Apartment::Tenant.switch(tenant) { ... } or call ' \
              'Apartment::Tenant.switch!(tenant).')
      end

      # Predicate: is the effective tenant a real, NON-default tenant?
      # (Identity axis — reads Tenant.current, default fallback included.)
      # False for nil/empty current (e.g. switch!("") bypasses name validation)
      # and false when no default_tenant is configured and no tenant is active.
      def in_tenant?
        c = current.to_s
        !c.empty? && c != default_tenant.to_s
      end

      # Predicate: is the effective tenant the default tenant?
      # (Identity axis.) False when no default_tenant is configured.
      def in_default_tenant?
        default = default_tenant
        !default.nil? && current.to_s == default.to_s
      end

      # Guard: raise unless the effective tenant is a real, non-default tenant.
      # Returns the normalized tenant name on success (a documented convenience;
      # the cache recipe uses cache_namespace, not this return, for the proc).
      def require_tenant!
        return current.to_s if in_tenant?

        raise(Apartment::TenantRequired, current)
      end

      # Guard: raise unless the effective tenant is the default tenant. Returns
      # the normalized default name on success. Raises DefaultTenantNotConfigured
      # when no default_tenant is configured (a nil keyspace is a silent leak).
      def require_default_tenant!
        default = default_tenant
        raise(Apartment::DefaultTenantNotConfigured) if default.nil?
        return default.to_s if current.to_s == default.to_s

        raise(Apartment::DefaultTenantRequired.new(current, default))
      end

      # Routed cache namespace helper: asserts a real, non-default tenant and
      # returns its normalized name. Intended as a fail-closed cache namespace
      # proc — `namespace: -> { Apartment::Tenant.cache_namespace }`.
      def cache_namespace
        require_tenant!
      end

      # Establish the default/pinned tenant context for the block. On exit or
      # raise, restores the prior Current.tenant (including nil) and resets
      # Current.previous_tenant to nil — same single-level (non-stacking) contract
      # as switch/switch! (except a call already in the default context, which is
      # the no-op fast path below). Enters default via a direct Current.tenant assignment
      # that bypasses guard_default_tenant_switch!, so it is NOT blocked by
      # default_tenant_switch_allowed = false. Use for pinned/global work (e.g.
      # writing app-wide cache keys).
      #
      # Raises DefaultTenantNotConfigured when no default_tenant is configured,
      # mirroring require_default_tenant! — entering a nil keyspace for pinned
      # work is a silent leak, not a valid global context.
      def with_default_tenant
        raise(ArgumentError, 'Apartment::Tenant.with_default_tenant requires a block') unless block_given?

        default = default_tenant
        raise(Apartment::DefaultTenantNotConfigured) if default.nil?

        # Fast path: already in the default context, so entering it is a no-op —
        # skip the assign/restore, leaving previous_tenant untouched. to_s matches
        # the sibling guards (symbol/string default); ambient nil ('') never matches
        # a real default, so it takes the full path below. No ensure here: relies on
        # the block restoring its own context, true for block-form switch. See
        # docs/designs/with-default-tenant-short-circuit.md.
        return yield if Current.tenant.to_s == default.to_s

        previous = Current.tenant
        callbacks = switch_callbacks?
        entered = false
        begin
          run_switch_callbacks(callbacks) do
            Current.tenant = default
            Current.previous_tenant = previous
            entered = true
          end
          ensure_entered!(entered, default)
          yield
        ensure
          restore_tenant(previous, callbacks: callbacks && entered)
        end
      end

      # Initialize: resolve excluded_models shim, then process pinned models.
      def init
        resolve_excluded_models_shim
        adapter.process_pinned_models
      end

      # Delegate lifecycle operations to the adapter.
      def create(tenant)
        adapter.create(tenant)
      end

      def drop(tenant)
        adapter.drop(tenant)
      end

      def migrate(tenant, version = nil)
        adapter.migrate(tenant, version)
      end

      def seed(tenant)
        adapter.seed(tenant)
      end

      # Iterate over all tenants, switching into each for the duration of the block.
      # Accepts an optional tenant list; defaults to tenants_provider.
      # Fail-fast: raises immediately if a block raises for any tenant;
      # tenants after the failing one are not visited.
      #
      # release_connection: when true, release leased connections after each
      # tenant so the reaper can evict finished tenants' pools mid-run. v4 keys a
      # pool per "tenant:role"; a fan-out whose block leaves a connection checked
      # out (raw ActiveRecord::Base.connection use, an open transaction, a long-
      # held connection) would otherwise hold one warm connection per visited
      # tenant. Modern query methods (create!, where, ...) check the connection
      # back in themselves (Rails 7.2+), so a fan-out of only those needs no
      # release — but when in doubt for a large fan-out, pass it; it is a cheap
      # no-op when there is nothing to release.
      #
      # WARNING: the release is handler-wide (clear_active_connections!(:all)) —
      # it drops EVERY connection leased to the current execution context, across
      # all pools and roles, not just the tenant pool. Do NOT use it inside an
      # outer ActiveRecord::Base.transaction, or while holding a non-tenant
      # connection you mean to keep. Fail-fast: a raising block still aborts the
      # fan-out, but the failing tenant's connection is released first — the
      # release is best-effort cleanup (in an ensure), not iteration semantics.
      def each(tenants = nil, release_connection: false)
        raise(ArgumentError, 'Apartment::Tenant.each requires a block') unless block_given?

        tenants ||= Apartment.tenant_names
        tenants.each do |tenant|
          switch(tenant) { yield(tenant) }
        ensure
          # Handler-wide (:all) covers writing + reading roles — the gem's
          # established release call (see memory_stability_spec). In an ensure so
          # a raising tenant is still released; the exception then propagates and
          # halts the fan-out (fail-fast preserved). Best-effort: a release
          # failure must never mask the block's exception, so it is rescued and
          # warned rather than raised out of the ensure.
          if release_connection
            begin
              ActiveRecord::Base.connection_handler.clear_active_connections!(:all)
            rescue StandardError => e
              warn("[Apartment::Tenant.each] connection release failed: #{e.class}: #{e.message}")
            end
          end
        end
      end

      # Block-scoped override of the tenant resolver. For the duration of the
      # block, every "what tenants do we have?" call site (Apartment.tenant_names,
      # Tenant.each, Migrator, SchemaCache, CLI commands) reads from +source+
      # instead of config.tenants_provider.
      #
      # The override is in-process, fiber-safe, and block-local. It does NOT
      # automatically propagate to ActiveJob workers, child threads, or other
      # processes — pass tenant names as job arguments if cross-process scoping
      # is required.
      #
      # Accepted shapes for +source+:
      #
      #   * A callable (responds to +:call+) — re-evaluated on every
      #     +Apartment.tenant_names+ access inside the block. Use a frozen Array
      #     instead if you need a stable snapshot.
      #   * A String or Symbol — coerced to a single-element Array of strings.
      #   * An Array of String/Symbol — coerced to an Array of strings.
      #
      # Anything else (+nil+, Hash, arbitrary object) raises ArgumentError. Empty
      # arrays are honored — Tenant.each yields zero times. Nesting fully
      # replaces the outer override; the previous value is restored on block
      # exit (including via raise).
      #
      # The accepted shapes are intentionally broader than +config.tenants_provider+,
      # which requires a callable. The block override targets test-suite ergonomics
      # where a literal list is the natural call shape; the configured provider stays
      # callable-only because production tenant lists are nearly always backed by a
      # query that should resolve at access time. The contract that internal callers
      # see — what +Apartment.tenant_names+ returns — is identical: an object that
      # responds to +:each+, validated at resolution.
      #
      #   Apartment::Tenant.with_tenants_provider(['acme', 'widgets']) do
      #     Apartment::Tenant.each { |t| ... }       # yields acme, widgets only
      #   end
      #
      #   Apartment::Tenant.with_tenants_provider(-> { Account.recent.pluck(:id) }) do
      #     Apartment::Tenant.each { |t| ... }
      #   end
      def with_tenants_provider(source)
        raise(ArgumentError, 'Apartment::Tenant.with_tenants_provider requires a block') unless block_given?

        override = coerce_tenant_override(source)

        previous = Current.tenant_override
        Current.tenant_override = override
        begin
          yield
        ensure
          Current.tenant_override = previous
        end
      end

      # Convenience splat over with_tenants_provider for the common case of an
      # enumerated list of names.
      #
      #   Apartment::Tenant.with_tenants('acme', 'widgets') do
      #     Apartment::Tenant.each { |t| ... }
      #   end
      def with_tenants(*names, &)
        with_tenants_provider(names, &)
      end

      # Pool stats delegated to pool_manager.
      def pool_stats
        Apartment.pool_manager&.stats || {}
      end

      # Clear the schema cache on warm tenant pools (and the default pool) in
      # THIS PROCESS, so the next query re-reflects the database. Use after DDL
      # on a pinned/shared table (which N warm tenant pools may have cached) or
      # after manual DDL in a console. Lazy: clears now, repopulates from the DB
      # on next access (not from any dump file).
      #
      # Current-process only — it cannot reach other workers' pools; fleet-wide
      # DDL still needs a rolling restart. Clears schema reflection only, not
      # prepared statements (AR self-heals those on PostgreSQL) and not model
      # @columns_hash (call Model.reset_column_information or restart for that).
      # Not a linearized barrier: an in-flight request may use metadata it
      # already read. Intended for console / post-migrate / low-traffic use.
      #
      # tenant: nil clears all warm tenant pools + the default pool. A tenant
      # name clears only that tenant's warm pools (+ the default pool when the
      # name is the default tenant). Returns the count of pools cleared.
      #
      # Role scope: warm tenant pools are cleared across all roles (the pool key
      # is "tenant:role"), but the default pool is cleared only for the CURRENT
      # role. A multi-role app with a :reading default replica should call once
      # per role (e.g. inside connected_to(role: :reading)) to clear the replica
      # default pool too. For pinned/shared-table DDL, prefer the unscoped form
      # (no tenant arg) — a tenant-scoped call clears only that tenant's pools.
      def reload_schema_cache!(tenant = nil)
        pools = []
        Apartment.pool_manager&.each_pair do |key, pool|
          pools << pool if tenant.nil? || key.start_with?("#{tenant}:")
        end
        default_pool = default_schema_cache_pool(tenant)
        pools << default_pool if default_pool

        pools.each { |pool| pool.schema_cache.clear! }
        pools.size
      end

      private

      # The default pool to clear for reload_schema_cache!, or nil when it should
      # be excluded (a real-tenant scope, or no default tenant configured). The
      # ConnectionHandling patch routes connection_pool by Current.tenant, so we
      # enter default context to get the real default pool, not a tenant one;
      # guarded on `default` because with_default_tenant raises with no default.
      def default_schema_cache_pool(tenant)
        default = default_tenant
        return nil unless default
        return nil unless tenant.nil? || tenant.to_s == default.to_s

        with_default_tenant { ActiveRecord::Base.connection_pool }
      end

      # Raise when default_tenant_switch_allowed is false and the caller is
      # block-switching into the default tenant. switch! and reset are exempt:
      # neither enters this guard, so they remain the legitimate paths into
      # the default tenant under strict mode.
      def guard_default_tenant_switch!(tenant)
        cfg = Apartment.config
        return if cfg.nil? || cfg.default_tenant_switch_allowed
        return if cfg.default_tenant.nil?
        return unless tenant.to_s == cfg.default_tenant.to_s

        raise(Apartment::ApartmentError,
              "switch(#{cfg.default_tenant.inspect}) is disabled by " \
              'default_tenant_switch_allowed = false. Inside a block scope, call ' \
              'Apartment::Tenant.reset to re-enter the default tenant. For non-block ' \
              'scopes (suite bootstrap, before(:context)), use Apartment::Tenant.switch!(name).')
      end

      # Validate and coerce a +with_tenants_provider+ source argument.
      # Callables pass through. String, Symbol, and Arrays of String/Symbol
      # become a frozen Array<String>. Everything else raises ArgumentError —
      # silently coercing nil/Hash/random objects produces tenant names like
      # "" or "[:k, v]" that fail far from the call site.
      def coerce_tenant_override(source)
        return source if source.respond_to?(:call)

        names = wrap_tenant_names(source)
        validate_tenant_name_array!(names)
        names.map(&:to_s).freeze
      end

      def wrap_tenant_names(source)
        case source
        when String, Symbol then [source]
        when Array          then source
        else
          raise(ArgumentError,
                'Apartment::Tenant.with_tenants_provider expects a callable, ' \
                "String, Symbol, or Array of String/Symbol; got #{source.class}")
        end
      end

      def validate_tenant_name_array!(names)
        return if names.all? { |n| n.is_a?(String) || n.is_a?(Symbol) }

        raise(ArgumentError,
              'Apartment::Tenant.with_tenants_provider Array entries must be ' \
              'String or Symbol')
      end

      # Leaves the tenant when Apartment::Current is reset (the Rails executor at
      # the end of each request or job, a suite's after hook), so the :switch
      # callbacks run there too and context a callback loaded (Time.zone, a
      # thread local) cannot outlive its tenant. Runs before the reset, with a
      # tenant set: a :before callback sees the tenant being left, an :after
      # callback none. A raising callback is reported, not raised, so the reset
      # still clears every attribute at the execution boundary.
      #
      # A callback that resets Current itself re-enters this through the
      # before_reset hook while the tenant is still set; the flag ends that
      # recursion there, and that inner reset clears the attributes. It lives in
      # IsolatedExecutionState, not on Current, because the reset it guards
      # would clear an attribute, and a fresh execution context swaps Current
      # out. Only the call that set it clears it.
      def leave_tenant_on_reset
        return if Current.tenant.nil? || ActiveSupport::IsolatedExecutionState[LEAVING_ON_RESET]
        return unless switch_callbacks?

        ActiveSupport::IsolatedExecutionState[LEAVING_ON_RESET] = true
        begin
          run_switch_callbacks(true) do
            Current.tenant = nil
            Current.previous_tenant = nil
          end
        ensure
          ActiveSupport::IsolatedExecutionState.delete(LEAVING_ON_RESET)
        end
      rescue StandardError => e
        ActiveSupport.error_reporter.report(e, handled: true, source: 'apartment')
      end

      # Runs the adapter's :switch callbacks around a change of tenant, as v3's
      # adapter switch! did, so `AbstractAdapter.set_callback(:switch, ...)` fires
      # on entering a tenant and on leaving it: a :before callback sees the tenant
      # being left, an :after callback the tenant entered. +callbacks+ is
      # switch_callbacks?, decided once on entering a block and passed to its
      # restore, so a switch without any callback stays a plain CurrentAttributes
      # assignment and never resolves the adapter.
      def run_switch_callbacks(callbacks, &)
        return yield unless callbacks

        adapter.run_callbacks(:switch, &)
      end

      # A :switch callback can halt the change of tenant without raising (a
      # :before callback that throws :abort, an :around callback that does not
      # yield), or leave another tenant current (an :after callback that calls
      # switch! or resets Apartment::Current). Entering a tenant raises then
      # rather than run the caller's work under the wrong tenant. Names compare
      # as strings, as with_default_tenant's fast path does. Leaving needs no
      # check: restore_tenant assigns the previous tenant again after the
      # callbacks, and a reset of Current clears every attribute after
      # leave_tenant_on_reset.
      def ensure_entered!(entered, tenant)
        raise(TenantSwitchHalted, tenant) unless entered
        return if Current.tenant.to_s == tenant.to_s

        raise(TenantSwitchHalted.new(tenant, current: Current.tenant))
      end

      # Scans the adapter classes first, so a switch never resolves the adapter
      # when no :switch callback is set anywhere (a callback set on
      # AbstractAdapter reaches every subclass, one set on a concrete adapter
      # lives on that class only), then answers for the adapter in use.
      def switch_callbacks?
        base = Apartment::Adapters::AbstractAdapter
        return false if [base, *base.descendants].all? { |klass| klass.__callbacks[:switch].empty? }

        current = adapter
        current.is_a?(base) && !current.class.__callbacks[:switch].empty?
      end

      # Leaves the tenant on the way out of a block switch, and out of a switch!
      # whose :after callback left another tenant current. The assignment is
      # repeated after the callbacks so a raising callback cannot leave the
      # entered tenant in place. +callbacks+ is false when entering never
      # completed (a :before callback raised): the tenant never changed, so
      # there is nothing to leave. +previous_tenant+ is what switch! found
      # there; a block's scope always ends with nil.
      def restore_tenant(previous, callbacks:, previous_tenant: nil)
        run_switch_callbacks(callbacks) do
          Current.tenant = previous
          Current.previous_tenant = previous_tenant
        end
      ensure
        Current.tenant = previous
        Current.previous_tenant = previous_tenant
      end

      def assign_current(snapshot)
        Current.tenant = snapshot[:tenant]
        Current.previous_tenant = snapshot[:previous_tenant]
        Current.tenant_override = snapshot[:tenant_override]
        Current.migrating = snapshot[:migrating]
        nil
      end

      def adapter
        Apartment.adapter or
          raise(ConfigurationError, 'Apartment adapter not configured. Call Apartment.configure first.')
      end

      # Tag Rails.logger with the tenant and return the callable that removes
      # the tag, or nil when tagging is off. The tag lasts as long as the tenant
      # does: #switch removes it when its block returns, the elevator when Rack
      # closes the response body, so lines a streamed body logs keep it. This is
      # the push_tags/pop_tags pair Rails::Rack::Logger uses to keep its request
      # tags until the body closes. The block form of #tagged cannot outlive its
      # block, and through a BroadcastLogger with two tagged loggers it runs the
      # block once per logger. pop_tags goes to the logger that was tagged, even
      # if Rails.logger is reassigned in between; like #switch_and_hold's
      # release, it must run on the thread or fiber that pushed, since the tag
      # stack lives in ActiveSupport::IsolatedExecutionState.
      def push_tenant_log_tag(tenant)
        return unless tagged_logging?

        logger = Rails.logger
        logger.push_tags("tenant=#{tenant}")
        -> { logger.pop_tags(1) }
      end

      def tagged_logging?
        Apartment.config&.active_record_log && defined?(Rails) &&
          Rails.logger.respond_to?(:push_tags) && Rails.logger.respond_to?(:pop_tags)
      end

      # Resolve config.excluded_models strings into pinned model registrations.
      # This is the deprecated compatibility path — new code should use
      # `include Apartment::Model` + `pin_tenant` in each model.
      def resolve_excluded_models_shim
        return if Apartment.config.excluded_models.empty?

        Apartment.config.excluded_models.each do |model_name|
          klass = model_name.constantize
          next if Apartment.pinned_models.include?(klass)

          Apartment.register_pinned_model(klass)
        rescue NameError => e
          raise(Apartment::ConfigurationError,
                "Excluded model '#{model_name}' could not be resolved: #{e.message}")
        end
      end
    end
  end
end
