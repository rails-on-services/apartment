# Upgrading to Apartment v4

## Requirements

- Ruby 3.3+
- Rails 8.1+
- PostgreSQL 14+
- MySQL 8.4+
- SQLite3

## What Changed and Why

v4 replaces the thread-local tenant switching model with pool-per-tenant architecture: each tenant gets a dedicated connection pool, eliminating cross-thread tenant leakage (a persistent problem in ActionCable, Sidekiq, and fiber-based servers). Tenant context is tracked via `ActiveSupport::CurrentAttributes`, fiber-safe under `:fiber` isolation (Rails' default is `:thread`; see Connection Model below). Configuration is immutable after boot (`Config#freeze!` runs after `Apartment.configure`). Global models use a declarative `pin_tenant` call on each class instead of a centralized config list.

For the design rationale behind the pool-per-tenant connection model — why isolation moved out of a mutable `search_path` and into the pool, and why fully-qualified table names (a common adopter question) was not adopted as the gem default — see [`designs/v4-connection-model-rationale.md`](designs/v4-connection-model-rationale.md).

## Breaking Changes

### Configuration

`config.tenant_names` has been removed. Use `config.tenants_provider` instead; it must be a callable (proc or lambda). The convenience method `Apartment.tenant_names` still works — it is now the single resolver used internally by `Tenant.each`, `Migrator`, `SchemaCache`, and the CLI commands. It honors a per-block override set via `Apartment::Tenant.with_tenants_provider` / `Apartment::Tenant.with_tenants` when one is active, and validates that the resolved value responds to `:each` (raising `ConfigurationError` otherwise — previously this check ran only in `Tenant.each`).

The block override and the configured provider accept different input shapes by design. `config.tenants_provider` is callable-only: production tenant lists are nearly always backed by a query that should resolve at access time, and the static-list shape from v3 (`config.tenant_names = [...]`) was removed deliberately. `with_tenants_provider` additionally accepts a String, Symbol, or Array of String/Symbol because its primary use case is test-suite ergonomics, where a literal list is the natural call shape — `Tenant.with_tenants('acme', 'widgets')` reads better than wrapping every spec in a lambda. The contract that consumers see — what `Apartment.tenant_names` returns — is identical regardless of source: an object responding to `:each`, validated at resolution.

`config.tenant_strategy` is now required. Supported values: `:schema` (PostgreSQL schema-per-tenant) and `:database_name` (separate database per tenant). Additional strategies (`:shard`, `:database_config`) are reserved for future use and will raise `AdapterNotFound` if configured today.

`config.use_schemas` and `config.use_sql` have been removed. Use `tenant_strategy` for the isolation model and `schema_load_strategy` (`:schema_rb` or `:sql`) for schema loading on tenant creation.

`config.app_role` has been removed and `config.migration_role` is now `config.ddl_role`. Neither key existed in v3, so this affects only adopters who ran a v4 alpha. `ddl_role` is the same Symbol with a wider contract: every statement Apartment issues against a tenant runs on it, tenant drop included, and seeding still does not. Privilege policy moved to `config.tenant_privilege_policy`, a callable invoked once before the schema import and once after; `Apartment::Privileges.standard(grant_to: 'app_user')` reproduces what the old String form granted, with `ALTER DEFAULT PRIVILEGES FOR ROLE` now explicit. There is no shim: the String form silently granted nothing on two of the four adapters, and preserving that was worse than breaking it. See [RBAC](rbac.md).

Dropping a tenant is a behaviour change worth checking before you upgrade. `drop_tenant` now runs on `ddl_role` like create does, because `DROP SCHEMA` requires ownership and the container is owned by `ddl_role`. If you drop tenants today from a role that happens to hold the privilege, that role is no longer the one executing the drop.

v3's `Apartment.db_migrate_tenants = false`, set in the Rakefile before `load_tasks`, is now `config.auto_migrate_tenants = false` in the `Apartment.configure` block, and `APARTMENT_AUTO_MIGRATE_TENANTS` overrides it for one run (see [Migrations](../README.md#migrations)). The hook it turns off is narrower in v4: tenants migrate after `db:migrate`, the primary database's `db:migrate:NAME`, and `db:prepare` only (v3 did not hook `db:prepare`). v3 also ran tenant tasks after `db:rollback`, `db:migrate:up`, `db:migrate:down`, `db:migrate:redo`, and `db:seed`, and before `db:drop`. v4 has no tenant counterpart for `db:migrate:up`, `db:migrate:down`, `db:migrate:redo`, or dropping every tenant (`apartment:drop` takes one name); run `apartment:rollback` or `apartment:seed` yourself where you relied on those. A hook you add back for them can ask `Apartment.auto_migrate_tenants?`, which honours the same config and environment variable.

Config is frozen after `Apartment.configure`. No runtime mutation; attempting to change config values after boot raises `FrozenError`.

Before/after:

```ruby
# v3
Apartment.configure do |config|
  config.excluded_models = %w[User Company]
  config.tenant_names = -> { Customer.pluck(:subdomain) }
  config.use_schemas = true
end

# v4
Apartment.configure do |config|
  config.tenant_strategy = :schema
  config.tenants_provider = -> { Customer.pluck(:subdomain) }
end
```

`default_tenant` auto-defaults to `'public'` for `:schema` strategy, matching v3 behavior. If you previously set it explicitly, you can remove the line. If your primary schema is something other than `public` (e.g., `shared`), set `config.default_tenant` to match. For `:database_name` strategy, you still need to set it.

### Tenant API

`Apartment::Tenant.switch` now requires a block. The manual switch/reset pattern (`switch!` then `reset` in `ensure`) is replaced by block-scoped switching that guarantees cleanup:

```ruby
# v3
Apartment::Tenant.switch!(tenant)
# ... work ...
ensure
  Apartment::Tenant.reset!

# v4
Apartment::Tenant.switch(tenant) do
  # ... work ...
end
```

`switch!` still exists for console/REPL use but is discouraged in application code. `switch!` is **not deprecated** — it remains the correct primitive for non-block scopes (suite bootstrap, `before(:context)` hooks, structural test setup where an `around` can't reach in). The "prefer blocks" guidance applies when a block is natural.

`Apartment::Tenant.current` is unchanged between v3 and v4.

**A switch no longer checks that the tenant exists.** v3's switch changed the connection (`SET search_path`, or a connect to the tenant's database) and raised `Apartment::TenantNotFound` when the schema or database was missing. A v4 switch only sets `Apartment::Current.tenant`; the tenant's pool is built by the first query, so a missing tenant fails there instead, with the engine's own error in every environment, or not at all: on PostgreSQL schema-per-tenant, PostgreSQL skips a missing schema in `search_path` and the query falls through to the persistent schemas, so it raises an undefined-table error (`PG::UndefinedTable`) only when no persistent schema has a table of that name. When one does, the query reads and writes that table instead, with nothing raised. SQLite creates a missing tenant's database file on connect, so the query runs against an empty database, and in development and test the pending-migration check reports that file as pending (`Apartment::PendingMigrationError`). Requests are covered by the elevator's tenant validation (see [Elevator Tenant Validation](#elevator-tenant-validation)). Code outside a request that rescued `TenantNotFound` around a switch (jobs, rake tasks, admin tools) gets no exception to rescue; check first:

```ruby
raise(Apartment::TenantNotFound, tenant) unless Apartment::Tenant.valid?(tenant)

Apartment::Tenant.switch(tenant) { ... }
```

`Tenant.valid?` is the check the elevator makes: the default tenant is always valid, and any other name goes to `tenant_validator`, which answers from `tenants_provider`, not from the database. A blank name is invalid rather than the default tenant, so code that passes `nil` to mean the default should pass `Apartment::Tenant.default_tenant`. While `tenants_provider` is failing, the built-in validator fails open (see [Elevator Tenant Validation](#elevator-tenant-validation)), so this guard lets any name through until the provider recovers. On 4.0.0.alpha15 and earlier, write that rule out: `tenant.to_s == Apartment::Tenant.default_tenant.to_s || Apartment.tenant_validator.call(tenant)`. With `config.tenant_validator = false` (see [Elevator Tenant Validation](#elevator-tenant-validation)) it accepts every name, so the guard checks nothing: the elevator that made it redundant for requests does not see jobs or rake tasks. Those callers then need their own check, such as `tenant.to_s == Apartment::Tenant.default_tenant.to_s || Apartment.config.tenants_provider.call.map(&:to_s).include?(tenant.to_s)` where listing the tenants is cheap enough. The same laziness affects code that switches into a tenant and then creates it: it works while nothing queries before `Tenant.create`, but a query there builds the tenant's pool against a schema that doesn't exist yet, and in development `check_pending_migrations` rejects that pool. Create the tenant first, or switch only around work that runs after the create.

**Apps that wrap `Apartment::Tenant.switch`** (a module prepended onto `Apartment::Tenant.singleton_class`, to load per-tenant context or check the tenant exists) should move that code into a `:switch` callback: the v4 elevator enters a request's tenant without calling `switch`, and `active_job_tenant_propagation` puts the caller's tenant back after an inline job without calling it, so the wrapper no longer runs for either. Callbacks run on every change of tenant, the elevator's included; see [Callbacks](../README.md#callbacks).

### New v4 predicates and guard (optional)

Two new predicates and a config flag landed in 4.0.0.alpha3 to support strict tenant discipline. All are opt-in; defaults preserve existing behavior.

```ruby
# Predicate: was a tenant explicitly entered?
Apartment::Tenant.tenant_switched?          # reads Current.tenant directly, ignores default fallback

# Test-time assertion: raise when no explicit tenant is active
Apartment::Tenant.assert_tenant_switched!
Apartment::Tenant.assert_tenant_switched!(message: 'spec must declare a tenant')

# Config: opt-in guard on switch(default_tenant) { ... }
Apartment.configure do |config|
  config.default_tenant_switch_allowed = false  # raises on switch(default_tenant) block form
end
```

`Tenant.reset` and `Tenant.switch!` bypass the guard by design — they are the documented paths back to the default tenant under strict mode. Defaults to `true` (permissive) for all strategies; opt in to `false` for new PostgreSQL `:schema` apps that want strict semantics from day one.

v4 also adds the identity-axis guards for runtime (non-test) code: `require_tenant!` / `require_default_tenant!`, predicates `in_tenant?` / `in_default_tenant?`, `with_default_tenant { }`, and `cache_namespace`. See [Tenant-Aware Caching](./caching.md). The explicitness-axis methods `inside_tenant?` / `assert_inside_tenant!` were **renamed** to `tenant_switched?` / `assert_tenant_switched!` with no aliases.

v4 relocated the configured default tenant to `Apartment.config.default_tenant`, but `Apartment::Tenant.default_tenant` remains available as a reader (it returns `Apartment.config&.default_tenant`). Code that read the default tenant on v3 keeps working unchanged.

See [Testing with Apartment v4](./testing.md) for recipe-level guidance on strict discipline, cross-pool transaction visibility, and pinned-model cleanup.

### Models

`config.excluded_models` is deprecated. It still works in v4 as a compatibility shim (resolved at initialization time into pinned model registrations) but will be removed in v5.

The replacement is declarative: include `Apartment::Model` and call `pin_tenant` on each global model.

```ruby
# v3
Apartment.configure do |config|
  config.excluded_models = %w[User Company]
end

# v4
class User < ApplicationRecord
  include Apartment::Model
  pin_tenant
end

class Company < ApplicationRecord
  include Apartment::Model
  pin_tenant
end
```

`process_excluded_models` is deprecated; use `process_pinned_models` instead. The deprecated method still works (it delegates internally) but emits a deprecation warning.

### Middleware

The v4 Railtie auto-inserts elevator middleware after `ActionDispatch::Callbacks` when `config.elevator` is set. Remove any manual `config.middleware.use` or `config.middleware.insert_before` lines from your application config. If you need custom middleware positioning, skip `config.elevator` and use the standard Rails `config.middleware.insert_before` API directly.

Configure via symbol:

```ruby
Apartment.configure do |config|
  config.elevator = :subdomain
  # config.elevator_options = { excluded_subdomains: %w[www] }
end
```

Available elevators: `:subdomain`, `:first_subdomain`, `:domain`, `:host`, `:host_hash`, `:header`, `:generic`.

### Elevator Tenant Validation

Elevators now validate the resolved tenant before switching. An unknown subdomain (or any other unresolved tenant) raises `Apartment::TenantNotFound` — which the Railtie maps to a 404 — instead of failing deep in the first query with an opaque 500.

Validation runs by default via a built-in in-process validator. To disable it, or to supply your own:

```ruby
Apartment.configure do |config|
  config.tenant_validator = false              # disable validation
  # config.tenant_validator = ->(name) { ... } # or supply a custom callable
end
```

Configure `config.tenant_not_found_handler` for a custom not-found response instead of the default 404. See `docs/designs/elevator-tenant-validation.md` for the full design.

The built-in validator answers from `tenants_provider`, not from the database, so it says whether a name is in your tenant list, not whether its schema or database exists:

- It caches the names in memory for 5 minutes. The first lookup after that calls `tenants_provider` inline to reload them, and other requests use the old list until it finishes.
- A name it doesn't know triggers a reload, at most once every 5 seconds per process, so a tenant created by another process is usually recognised within seconds. A request that arrives during or just after another reload can still be rejected until the next one.
- `Tenant.create` and `Tenant.drop` update it at once in the process that ran them.
- While `tenants_provider` raises, or returns something that isn't Enumerable, it fails open: every name is valid, each failed reload logs an error, and it retries every 5 seconds.
- The default tenant is valid only if `tenants_provider` lists it. The elevator skips validation for the default tenant, and so does `Apartment::Tenant.valid?`; code that calls `Apartment.tenant_validator` directly has to exempt it too (see [Tenant API](#tenant-api)).
- With `config.tenant_validator = false`, every name is valid.

If your elevator subclass already rejects unknown tenants in `parse_tenant_name` (e.g., filtering against a shared cache of valid names), the validator is structurally redundant — set `config.tenant_validator = false`. See the design doc's *When to disable validation* section.

If you provision tenants outside `Apartment::Tenant.create` / `.drop` (raw `psql`, `pg_restore`, a separate schema-cloning job), call `Apartment::Lifecycle.notify_created(name)` / `notify_dropped(name)` after the schema is live. The lifecycle calls publish the `create.apartment` / `drop.apartment` notifications the validator subscribes to, so the new tenant is valid on the very next request instead of waiting for rebuild-on-miss. In-process only — multi-process propagation needs a custom validator (see the design doc's *Multi-process deployments* section).

### Connection Model

v4 uses pool-per-tenant instead of thread-local switching. Each tenant gets a dedicated `ActiveRecord::ConnectionAdapters::ConnectionPool` managed by `Apartment::PoolManager`.

> [!WARNING]
> **v4 does not make PgBouncer/RDS-Proxy transaction mode safe — do not assume the upgrade fixed pooling.** v4 removes the *per-request* `SET search_path` that v3 issued, but Rails still issues one per connection establishment, and under PgBouncer transaction mode that is enough to serve one tenant another tenant's rows, silently. Safe configurations are PgBouncer `session` mode, or `transaction` mode on **PostgreSQL 18+** with `search_path` tracked: PgBouncer 1.26 and newer track it by default, and older versions need `track_extra_parameters = IntervalStyle,search_path`. Through PgBouncer 1.26.1, tenants whose names differ only in letter case are unsafe even then. On PostgreSQL ≤ 17, transaction mode cannot be made safe. See [Connection Poolers](connection-poolers.md).
>
> This is not a v4 regression — v3 has the same exposure, and more of it. But if you are moving to v4 *because* of its pooler goals, read that guide before changing your pooler configuration.

Tenant context is stored in `Apartment::Current` (an `ActiveSupport::CurrentAttributes` subclass). Rails' default `ActiveSupport::IsolatedExecutionState.isolation_level` is `:thread`; v4 recommends `:fiber` for any fiber-aware concurrency. Set it in your Rails config:

```ruby
# config/application.rb
config.active_support.isolation_level = :fiber
```

The Railtie emits a boot-time warning when `isolation_level` is `:thread`.

Three caveats apply at `:fiber`:

- **`ActionController::Live`**: works out of the box under both `:thread` and `:fiber` isolation. Apartment v4 prepends `ActionController::Live#process` with `Apartment::Patches::LiveTenantPropagation`, which mirrors `Fiber.current.active_support_execution_state` onto `Thread.current`'s accessor for the duration of the request. Rails' own `share_with` then finds the right data and propagates *all* `CurrentAttributes` (apartment's tenant plus any app-defined ones) into the spawned streaming thread. No user code changes required for the standard case. This is a backport of [rails/rails#56902](https://github.com/rails/rails/pull/56902) and will become a redundant no-op once that change reaches a stable Rails release. Caveats:
  - **User-spawned threads or fibers inside a Live action** (`Thread.new { ... }`, `Async {}`, raw `Fiber.new`) are not covered and still need explicit `Apartment::Tenant.switch` wrapping — same contract `:fiber` isolation imposes everywhere else.
  - **`CurrentAttributes` mutations inside the streaming thread leak back to the parent fiber.** Rails' `share_with` performs a shallow `.dup` of the execution-state hash, so both the parent request fiber and the spawned streaming thread end up holding the same `Record` object by reference. If your Live action body mutates a `CurrentAttribute` (e.g., `Current.user = other_user`), that mutation is visible on the parent fiber after `process` returns. This is Rails' behavior, not introduced by the patch, but it's worth knowing about: prefer reading from `CurrentAttributes` inside the stream, not writing to them.

  See [`docs/designs/rails-boundary-tenancy.md`](designs/rails-boundary-tenancy.md).
- Child fibers spawned inside a request (`Fiber.new { ... }.resume`) get their own attribute store and do not inherit the parent fiber's `CurrentAttributes` — see [rails/rails#48279](https://github.com/rails/rails/issues/48279) (closed as "not planned"). Use `Apartment::Tenant.switch` inside the child fiber, not before it.
- **External enumeration runs on a fiber too.** `Enumerator#next` and `#peek` run the enumerator's block on a fiber of its own, so under `:fiber` isolation that block sees no tenant and its queries go to the default tenant. That covers an `Enumerator.new` or `Enumerator::Lazy` consumed with `next`, and library code that pulls rows that way (some streaming and CSV export helpers do); internal iteration (`each`, `find_each`, `in_batches`) is unaffected. Switch inside the enumerator's block, or stay on `:thread` isolation if such code is hard to find.

### Pinned Model Connections

What v3 did with excluded models depended on `use_schemas`. With `use_schemas = true`, v3's default, the PostgreSQL and MySQL schema adapters qualified each excluded model's table name with the default schema or database and kept the model on the shared connection, so its writes were already inside the tenant's transaction. With `use_schemas = false`, and on SQLite, v3 gave each excluded model its own pool via `establish_connection`.

v4 keeps pinned models on the tenant's connection wherever the engine can reach the pinned table from it:

| Strategy | Pinned model connection in v4 | Compared with v3 |
|---|---|---|
| PostgreSQL schema | Shares tenant connection (qualified table name) | Unchanged |
| MySQL / Trilogy | Shares tenant connection (qualified table name) | Unchanged from `use_schemas = true`; changed from `use_schemas = false`, which gave pinned models their own pool |
| PostgreSQL database-per-tenant | Separate pool | Unchanged |
| SQLite | Separate pool | Unchanged |

On the shared strategies, a pinned model uses the tenant's connection pool with a fully qualified table name (e.g. `public.delayed_jobs`), so its writes participate in the same transaction as tenant DML.

**Action required only if you ran MySQL or Trilogy with `use_schemas = false` on v3**, the one case where a pinned model moves from its own pool to the tenant's connection:

If your code assumes that pinned model writes survive a tenant transaction rollback (e.g., enqueuing a job and deliberately rolling back tenant data), set `force_separate_pinned_pool: true` in your Apartment config:

```ruby
Apartment.configure do |config|
  config.force_separate_pinned_pool = true
  # ...
end
```

`after_commit` callbacks still fire as before. The difference is that pinned model writes are now inside the tenant transaction, so an `ActiveRecord::Rollback` that aborts the transaction will also roll back pinned model writes. Apps using `after_commit` for job enqueueing are unaffected.

For MySQL multi-server setups where tenant databases are on different hosts, set `force_separate_pinned_pool: true`.

On the separate-pool path a pinned model gets a pool for each role its connection has: the `:writing` one, plus one for every other role the app connects with, such as the `:reading` role of `connects_to database: { writing: :primary, reading: :replica }`. Each is built from that role's own configuration with the default tenant's search path, so a pinned model read inside `connected_to(role: :reading)` goes to the replica's default tenant.

`pin_tenant` defers processing until the class body closes (when called after `Apartment.activate!`), so `self.table_name`, `table_name_prefix`, and `table_name_suffix` can appear anywhere in the class body. No ordering requirement between `pin_tenant` and table name configuration. For readability, declare table name configuration first thing in the class body, even before `include`/`prepend` statements. This works for standard `class MyModel < ApplicationRecord` definitions (source-parsed files loaded by Zeitwerk). For `MyModel = Class.new(ApplicationRecord) { ... }` style, the deferral cannot fire; call `Apartment.process_pinned_model(MyModel)` explicitly after assigning the constant.

Key config options for pool tuning:

| Option | Default | Description |
|--------|---------|-------------|
| `tenant_pool_size` | nil | Max connections per tenant pool; nil inherits the app's base pool size |
| `pool_idle_timeout` | 300 | Seconds an idle pool must exceed before it is eligible for reaping |
| `reaper_interval` | nil | Seconds between reap passes; nil derives from `pool_idle_timeout` |
| `max_tenant_pools` | nil | Ceiling on live tenant pools per process; enforced synchronously at create time |
| `max_tenant_connections` | nil | Ceiling on tenant-pool connections (requires `tenant_pool_size`); pool budget = `floor(value / tenant_pool_size)` |
| `max_total_connections` | nil | **Deprecated** (removed in v5); aliases `max_tenant_pools` |
| `pool_overflow_policy` | `:evict_idle` | At-capacity-with-no-idle-pool behavior: `:evict_idle` (soft) or `:raise` (hard) |
| `reap_in_test` | `false` | Keep the reaper running under `Rails.env.test?`; `true` avoids a boot guard for deployments that run test-env semantics |

### Raw SQL that names a pinned table

On PostgreSQL schema-per-tenant, a pinned model's table name is qualified with the default tenant's schema, `public.accounts` rather than `accounts`, with or without `force_separate_pinned_pool`, as v3's `excluded_models` did. SQL that Active Record builds from the name reaches the default tenant's table, including an association join from a tenant model (`Post.joins(:account)`) and a subquery. Through 4.0.0.alpha15 the flag left the name bare, so those joins read the tenant's copy of the table and returned no rows, with nothing raised.

Rails generates invalid SQL for a few query shapes on a schema-qualified table name, such as an alias or `from(subquery, Account.table_name)`, and raises `PG::SyntaxError` ([rails/rails#59736](https://github.com/rails/rails/issues/59736), open). Pinned models on the default path have always met these; with the flag they now do too.

An implicit `has_and_belongs_to_many` between a pinned model and a tenant model derives its join table from both table names, so the qualified name gives `public.accounts_tags`, the default tenant's table, rather than the tenant's `accounts_tags`. Use `has_many :through`, as the README recommends for pinned models, or name the table with `join_table:`. The default path has always derived it this way; with the flag it now does too.

SQL that names the table without going through the model is not covered. A tenant connection resolves a bare `accounts` through the tenant's `search_path`, and with `schema_load_strategy: :schema_rb` (or `:sql`) every tenant schema has its own copy of every table in the schema file, pinned ones included, empty and ahead of the default tenant. A raw query, a string `joins`, or a database view created in a tenant schema then reads the empty copy and returns no rows, with nothing raised. Name the default tenant's table explicitly when building SQL, and quote the schema and the table separately, so a schema such as `shared-data` or a mixed-case name still works:

```ruby
connection = Account.connection
accounts_table = [Apartment::Tenant.default_tenant, Account.table_name.split('.').last]
  .map { |name| connection.quote_table_name(name) }
  .join('.')
# => "public"."accounts"
```

Or use the pinned model's own queries (`Account.where(...)`, `post.account`) rather than SQL that names the table.

## Migration Steps

### Step 1: Update Configuration

Replace your `config/initializers/apartment.rb`:

```ruby
# Before (v3)
Apartment.configure do |config|
  config.excluded_models = %w[User Company]
  config.tenant_names = -> { Customer.pluck(:subdomain) }
  config.use_schemas = true
end

# After (v4)
Apartment.configure do |config|
  config.tenant_strategy = :schema
  config.tenants_provider = -> { Customer.pluck(:subdomain) }

  # Optional: auto-load schema into new tenants
  # config.schema_load_strategy = :schema_rb

  # Optional: elevator (replaces manual middleware insertion)
  # config.elevator = :subdomain
end
```

For MySQL, use `config.tenant_strategy = :database_name`.

### Step 2: Update Models

For each model previously listed in `config.excluded_models`:

1. Add `include Apartment::Model` to the class
2. Add `pin_tenant` below the include
3. Remove the model name from the `config.excluded_models` array

```ruby
class User < ApplicationRecord
  include Apartment::Model
  pin_tenant

  # ... rest of model
end
```

Once all models are converted, delete the `config.excluded_models` line entirely.

For third-party gem models you cannot modify directly, `config.excluded_models` remains available as a transitional escape hatch.

### Step 3: Update Tenant Switching

Find and replace manual switch/reset patterns:

```ruby
# Before
Apartment::Tenant.switch!(tenant)
do_work
ensure
  Apartment::Tenant.reset!

# After
Apartment::Tenant.switch(tenant) do
  do_work
end
```

`Apartment::Tenant.current` is unchanged between v3 and v4; no migration needed for code that reads the current tenant.

`Apartment::Tenant.reset` (no bang) is available for cases where you need to return to the default tenant outside a block; `reset!` no longer exists in v4.

### Step 4: Update Middleware

Remove manual middleware insertion from `config/application.rb` or environment configs:

```ruby
# Delete these lines
config.middleware.use Apartment::Elevators::Subdomain
config.middleware.insert_before ActionDispatch::Session::CookieStore, Apartment::Elevators::Subdomain
```

Instead, configure the elevator in your Apartment initializer:

```ruby
Apartment.configure do |config|
  config.elevator = :subdomain
end
```

The Railtie handles middleware insertion and ordering automatically.

### Step 5: Update Background Jobs

v4 keeps the tenant in `Apartment::Current`, which no job backend carries into a job on its own. Pick how your jobs get it:

- **Active Job jobs:** set `config.active_job_tenant_propagation = true`. Each job then runs in the tenant that was current when it was created, on every backend, and its record arguments load from that tenant. This includes jobs Rails enqueues for you (`deliver_later`, Active Storage).
- **Native Sidekiq jobs:** run `rails generate apartment:sidekiq` and commit the `config/initializers/apartment_sidekiq.rb` it writes. The file is yours to edit; re-run the generator to apply a later version of the template.

**Leaving `ros-apartment-activejob`:** remove it from the Gemfile, remove `include Apartment::ActiveJob` from `ApplicationJob` and any other job class that has it (without the gem, the constant is undefined and the class fails to load), and turn the setting on. Jobs it queued carry the `"tenant"` key the setting reads, so they keep their tenant. Boot raises `Apartment::ConfigurationError` while the gem is still required with the setting on, because both would switch every job, and warns while it is only bundled or the setting is off.

**Leaving `ros-apartment-sidekiq`** (or the original `apartment-sidekiq`, or a fork of it): run the generator in the same deploy that removes the gem, or drain the queue first, even when every job is an Active Job job. The companion kept the tenant only in Sidekiq's `"apartment"` key, which the generated middleware reads and the Active Job setting does not, so its queued jobs would otherwise run with no tenant. The generated file raises on load while the gem is loaded.

**Remove `Sidekiq::CurrentAttributes.persist("Apartment::Current")`** if you added it to work around v4. Sidekiq restores those attributes by assignment, which bypasses `Tenant.switch` (no `:switch` callbacks, no `tenant=` log tag, no strict-mode guard), carries `migrating` and `tenant_override` into every job, and makes the Active Job setting see the job as already in its tenant, so it skips the switch and its callbacks.

Passing the tenant and switching inside `perform` still works, and is what an app that uses neither option needs:

```ruby
# Sidekiq
class TenantJob
  include Sidekiq::Worker

  def perform(tenant, data)
    Apartment::Tenant.switch(tenant) do
      process(data)
    end
  end
end

# ActiveJob
class TenantJob < ApplicationJob
  def perform(tenant, data)
    Apartment::Tenant.switch(tenant) do
      process(data)
    end
  end
end
```

With this pattern, pass record IDs and load the records inside the switch: Active Job loads record arguments before `perform` runs, so a record passed as an argument loads before the switch, in the default tenant under a backend. If you have a Sidekiq middleware that wraps all jobs in a tenant switch, update it to use the block form as well.

### Step 6: Update Tests

Reset tenant state in your test helper:

```ruby
RSpec.configure do |config|
  config.before(:each) do
    Apartment::Tenant.reset
  end
end
```

Use block-based switching in specs:

```ruby
it 'creates tenant-scoped records' do
  Apartment::Tenant.switch('test_tenant') do
    expect(Post.count).to eq(0)
  end
end
```

### Step 7: Verify

1. Run your full test suite
2. Check connection pool behavior under load in staging: `Apartment::Tenant.pool_stats` returns per-tenant pool metrics
3. Monitor for `FrozenError` exceptions, which indicate code attempting to mutate config after boot
4. Verify elevator middleware position with `Rails.application.middleware` (should appear after `ActionDispatch::Callbacks`)

## connects_to Compatibility

**Common case:** `ApplicationRecord` using `connects_to` with roles (`:writing`, `:reading`) on the same database works correctly. Apartment's `ConnectionHandling` patch routes tenant-aware lookups through the connection pool hierarchy.

**Separate database models:** If a model uses `connects_to` to point at an entirely separate database (e.g., a shared analytics DB), add `include Apartment::Model` and `pin_tenant` to ensure it bypasses tenant switching.

**Read replicas:** `connected_to(role: :reading)` works correctly with pinned models; the pinned model's connection targets the default tenant regardless of the active role.

## Troubleshooting

### "No connection defined for tenant"

The tenant name returned by your `tenants_provider` does not match what was created. Verify:

```ruby
Apartment.config.tenants_provider.call
# => ["tenant_a", "tenant_b"]
```

Ensure these names match exactly what `Apartment::Tenant.create` received (case-sensitive).

### Connection pool sizing

By default (`tenant_pool_size = nil`) each tenant pool inherits the app's base pool size. **Set `tenant_pool_size` to at least the peak number of threads/fibers in one process that can touch the _same_ tenant at once** — a Sidekiq role's concurrency for a same-tenant job fan-out, for example. A smaller pool makes those threads block on connection checkout (v3's shared pool absorbed this; v4 partitions per tenant, so a same-tenant burst concentrates on one pool). It is a lazy ceiling — connections are created on demand and idle pools are reaped — so sizing for peak does not hold that many connections open at steady state.

Bound the fleet with either `max_tenant_pools` (a live-pool-count cap) or `max_tenant_connections` (a true tenant-pool connection ceiling; requires `tenant_pool_size`):

```ruby
Apartment.configure do |config|
  config.tenant_pool_size = 5          # >= peak same-tenant per-process concurrency
  config.max_tenant_connections = 250  # -> floor(250 / 5) = 50 tenant pools
end
```

The admission controller enforces `effective_pool_budget = min(max_tenant_pools, floor(max_tenant_connections / tenant_pool_size))`. Per-process tenant-pool connections ≤ `effective_pool_budget × tenant_pool_size`; the default pool and any separate pinned pool are additional. A tenant using multiple roles (`writing` + `reading`) holds one pool per role (`tenant:role` keys) and counts once per role against the budget.

Enforcement is synchronous at pool-creation time: a new pool that would breach the budget first evicts the least-recently-used *idle* pool inline. When every pool is pinned, in use, or not yet checked out, `pool_overflow_policy` decides — `:evict_idle` (default) allows the pool and emits a `cap_unmet` notification; `:raise` raises `Apartment::PoolCapacityReached`. For a hard external-pooler budget, pair `max_tenant_connections` with `:raise`. Idle pools are also reaped in the background after `pool_idle_timeout` seconds (on the `reaper_interval` cadence, which defaults to `pool_idle_timeout`). The `PoolReaper` never evicts the default tenant's pool.

> **`max_total_connections` is deprecated** (removed in v5). It always capped tenant-pool *count*, not connections, and now aliases `max_tenant_pools` — rename it. For a true connection ceiling, use `max_tenant_connections`.

### Thread safety

Always use block-scoped `switch` in application code. `switch!` without a block does not guarantee cleanup on exceptions and can leak tenant context across fibers or threads.

```ruby
# Safe
Apartment::Tenant.switch(tenant) { do_work }

# Unsafe in production (acceptable in console)
Apartment::Tenant.switch!(tenant)
```

### Frozen config errors

If you see `FrozenError: can't modify frozen Apartment::Config`, you have code that mutates config after boot. Move all configuration into the `Apartment.configure` block in your initializer. Tests that need different config values must call `Apartment.configure` again (which creates a fresh config object).
