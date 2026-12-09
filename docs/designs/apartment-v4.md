# Apartment v4 Design Spec

## Overview

Apartment v4 is a ground-up rewrite of the `ros-apartment` gem, replacing v3's thread-local `SET search_path` switching model with an immutable connection-pool-per-tenant architecture. The rewrite addresses fundamental concurrency, safety, and compatibility limitations in v3 while preserving its proven patterns (adapters, elevators, callbacks, excluded models).

**Primary goals:**
- Eliminate tenant context leakage via immutable per-tenant connection pools
- Full thread and fiber safety via `ActiveSupport::CurrentAttributes`
- ~~PgBouncer/RDS Proxy compatibility (reduced session pinning via connection-level config)~~ — **partially unreachable; see the honest statement below.** v4 removes the *per-switch* `SET search_path`, which is what makes a connection ceiling and session-mode pooling practical. It does **not** make transaction-mode pooling work by itself: PgBouncer needs PG 18+ and `track_extra_parameters`, and RDS Proxy pins Rails regardless of Apartment. (W4 spike, 2026-07-12.)
- Rails 8.1 support; Ruby 3.3+
- Sub-millisecond tenant switching for cached pools

**Build approach:** Fresh branch off `development`. The v4 alpha branch (`man/spec-restart`) serves as reference architecture. Production-hardened v3.3-3.4 features (parallel migrations, multi-db rake tasks, Rails 8.x compatibility) are ported and adapted.

**What this is not:** An incremental refactor of v3. This is a clean break with a deprecation bridge in v3.5.

## Context & Motivation

### Problems with v3

1. **Thread-local tenant state** (`Thread.current[:apartment_adapter]`): Not fiber-safe, breaks with `load_async`, `ActionController::Live`, and async frameworks. (#199, #239, #304)
2. **`SET search_path` switching**: Causes session pinning in PgBouncer/RDS Proxy transaction mode, preventing connection reuse. (#302)
3. **Connection leaks under load**: `establish_connection` called per switch creates unbounded connections with multiple workers/threads. (#323)
4. **Rails 8.1 schema dump regression**: `public.` prefix in `schema.rb` breaks tenant table creation. (#341)
5. **Cross-thread state sharing**: No safe propagation of tenant context to background jobs, async queries, or streaming responses.

### Prior art

- **PR #327** (`man/spec-restart`): v4 alpha with pool-per-tenant, `CurrentAttributes`, `TenantConnectionDescriptor`. Mostly complete but WIP — missing rake tasks, CLI, some strategy stubs (`NotImplementedError`), and v3.3-3.4 features.
- **Discussion #312**: Community input on concurrency, fiber safety, `CurrentAttributes`, Rails connection pool integration, schema dumping.
- **37signals Writebook**: Rails 8 native multi-tenancy via `connected_to(tenant:)` with SQLite-per-tenant. Validates the direction but lacks schema-based tenancy, lifecycle management, and middleware.

### What v4 preserves from v3

- Adapter pattern (PostgreSQL, MySQL, SQLite — database-specific implementations behind unified API)
- Elevator middleware (Rack-based tenant detection from request attributes)
- Callback system (`ActiveSupport::Callbacks` on `:create` and `:switch`)
- Excluded models (shared tables pinned to default tenant)
- Configuration philosophy (dynamic tenant discovery via callable, fail-fast validation)
- Parallel migration infrastructure (simplified for pool-per-tenant)
- Multi-database rake task enhancement (v3.4.1)

## Version Requirements

| Dependency | Minimum | Rationale |
|-----------|---------|-----------|
| Ruby | 3.3+ | 3.2 EOL April 2026 |
| Rails | 8.1+ | Aligns with Rails support policy — 7.2 reached end-of-life 2026-08-09 and 8.0 stopped receiving bug fixes 2026-05-07; `migration_context` on `connection_pool` (not `connection`); no legacy connection handling shims |
| Sidekiq | No constraint | Auto-detected at boot; works on 7+ and 8+ via `CurrentAttributes` |
| PostgreSQL | 14+ | 13 and below EOL; schema-based tenancy baseline |
| MySQL | 8.4+ | 8.0 EOL April 2026; 8.4 LTS supported through 2032 |

## Architecture

### Core: Tenant Context via CurrentAttributes

```ruby
# lib/apartment/current.rb
class Apartment::Current < ActiveSupport::CurrentAttributes
  attribute :tenant
  attribute :previous_tenant
end
```

Replaces `Thread.current[:apartment_adapter]`. Benefits:
- Per-fiber store under `:fiber` isolation (each fiber gets its own attribute slot — required for fiber-aware servers like Falcon)
- Auto-reset between requests by Rails
- Natively propagated by Sidekiq 7+ and SolidQueue (job-runtime serialization, not in-process thread/fiber sharing)

**Caveats on isolation level and threads:**

- `ActiveSupport::IsolatedExecutionState.isolation_level` defaults to `:thread` (`activesupport-8.1.3/lib/active_support/isolated_execution_state.rb:74`). No `load_defaults` flips it; users opt into `:fiber` via `config.active_support.isolation_level = :fiber`. v4 recommends `:fiber` for fiber-aware servers; the Railtie warns when it observes `:thread`.
- `:fiber` does not cross OS threads. Worker threads (Rails' opt-in `load_async` executor — see "Async query correctness" — or any `Thread.new`) start with `Apartment::Current.tenant == nil` regardless of isolation level. `CurrentAttributes` provides no cross-thread propagation by itself.
- `ActionController::Live` (`actionpack-8.1.3/lib/action_controller/metal/live.rb:308-323`) spawns a child thread and calls `IsolatedExecutionState.share_with(t1, ...)` to copy state. Under `:thread`, `t1.active_support_execution_state` holds the state and the copy works. Under `:fiber` it doesn't, because the parent's state lives on `Fiber.current`, not on the Thread — Live's propagation breaks. Apartment v4 resolves this by prepending `ActionController::Live#process` with `Apartment::Patches::LiveTenantPropagation`, which mirrors `Fiber.current.active_support_execution_state` onto `Thread.current`'s accessor for the duration of `process(name)`. Rails' own `share_with(Thread.current, ...)` then finds the right hash and shallow-dups it into the spawned thread's root fiber — all `CurrentAttributes` propagate, not just apartment's tenant. This is a backport of rails/rails#56902 (released on rails main, not yet in any stable Rails). See `docs/designs/rails-boundary-tenancy.md`.

### Async query correctness: pool capture vs. consumer re-resolution

**The async executor itself is opt-in.** `ActiveRecord.async_query_executor` defaults to `nil` (`activerecord-8.1.3/lib/active_record.rb:289`), and in that mode `Relation#load_async` returns `load` synchronously (`relation.rb:1158-1170` — `return load if !c.async_enabled?`). Apps that want true off-thread execution set `config.active_record.async_query_executor = :global_thread_pool` or `:multi_thread_pool`; both build a `Concurrent::ThreadPoolExecutor` (`connection_pool.rb:906-924`). The remainder of this section assumes the user has opted in — in the default configuration the worker-vs-consumer distinction collapses (everything runs on the calling fiber) and pool routing reduces to the ordinary `Tenant.switch` contract.

Once the executor is enabled, the worker path is safe under v4 because `FutureResult` captures the connection pool reference at schedule time:

```ruby
# activerecord/lib/active_record/future_result.rb
def initialize(pool, *args, **kwargs)
  ...
  @pool = pool
end

def execute_or_skip
  ...
  @pool.with_connection do |connection| ... end
end
```

`ConnectionPool#schedule_query` (`connection_pool.rb:878-879`) posts `future.execute_or_skip` to `@async_executor` — the worker thread uses the captured `@pool` and never re-enters Apartment's `connection_pool` prepend. Routing happened before the thread switch, so the captured pool *is* the tenant pool.

What this does **not** cover, and what consumers must scope explicitly (citations are against `activerecord-8.1.3`):

- **Base rows are worker-routed.** `future.result` returns the captured-pool rows, so the *base* relation materializes correctly. What runs on the consumer fiber, however, may not.
- **Record callbacks.** `instantiate_records(rows)` runs inline on the consumer fiber (`lib/active_record/relation.rb#exec_queries` line 1437); any DB access from `after_find` / `after_initialize` callbacks re-enters Apartment's `connection_pool` prepend with the consumer-fiber's `Current.tenant`.
- **Preload (and `includes` when it picks preload).** `preload_associations(records)` (`relation.rb:1438`) issues secondary `SELECT` queries on the consumer fiber. `eager_load` is different — it folds into the main query as a `LEFT OUTER JOIN`, executes on the worker via the captured pool, and is safe.
- **Lazy associations.** `posts = Post.load_async; posts.first.user` re-resolves `User.connection_pool` at access time via `klass.with_connection do |c|` in `lib/active_record/associations/association.rb` line 268. On the consumer fiber.
- **Nested async on associations.** A loaded association may itself dispatch `scope.load_async.then(&:to_a)` (`association.rb:255-260`); the inner schedule re-reads `Current.tenant` on the consumer fiber.

If the consumer fiber is outside the original `Tenant.switch` block when any of the above happens, `Current.tenant` is nil, the prepend falls through to `super`, and the query silently runs against the **default-tenant pool** with no error. This is the dangerous failure mode.

**Contract for consumers:** scope `Tenant.switch` around the entire schedule-await-traverse region, not just the `load_async` call. The most common failure is exiting the switch block before the relation is materialized:

```ruby
# WRONG #1 — relation consumed *after* switch block exits.
# Subtle: base rows ARE tenant-correct because the worker uses the
# pool captured at schedule time. The leaks happen on the consumer fiber:
# preload (and `after_find`/`after_initialize` callbacks that query) and
# any lazy association resolve `connection_pool` against a nil tenant
# and hit the default pool.
relation = Apartment::Tenant.switch('acme') { Post.where(published: true).includes(:comments).load_async }
relation.to_a              # base posts: tenant rows. :comments preload: default pool. Mixed/wrong.
relation.first.comments    # already preloaded above → memoized; otherwise default pool

# WRONG #2 — load_async called outside switch entirely.
# Even the worker captures the wrong pool because routing happens at
# schedule time (before the executor.post).
relation = Post.load_async
Apartment::Tenant.switch('acme') { relation.to_a }  # already routed to default

# RIGHT — schedule and consume inside the same switch block.
Apartment::Tenant.switch('acme') do
  relation = Post.where(published: true).includes(:comments).load_async
  relation.to_a              # both the main query and preload run with tenant context
  relation.first.comments    # memoized from the preload
end
```

There is no built-in runtime detection for violations of this contract. The gem deliberately does not raise or warn on nil-tenant default-pool fallthrough -- the same code path serves both legitimate no-tenant access (gem internals, default-tenant ops, `connects_to`-managed databases) and the leak case, so a centralized check produces either false positives or maintenance debt. See `spec/integration/v4/async_query_correctness_spec.rb` for an executable demonstration of the failure mode and the fix; if you need detection in your own app, a custom prepend over `ActiveRecord::Base.connection_pool` (~15 lines) gated on `Apartment::Current.tenant.nil?` is sufficient.

### Core: Immutable Connection Pool Per Tenant

Each tenant gets its own connection pool with tenant-specific config baked in at creation time.

**PostgreSQL (schema strategy):**
```ruby
def resolve_connection_config(tenant)
  base_config.merge(
    schema_search_path: [tenant, *persistent_schemas].map { |s| %("#{s}") }.join(",")
  )
end
# Example: schema_search_path: '"acme","ext","public"'
```

**MySQL (database_name strategy):**
```ruby
def resolve_connection_config(tenant)
  base_config.merge(database: tenant_database_name(tenant))
end
```

No `SET search_path` at switch time. The connection *is* the tenant context. Pools are:
- **Lazily created** on first access
- **Cached** in a thread-safe `Concurrent::Map`
- **Evicted** when idle (configurable timeout, LRU)
- **Immutable** — config doesn't change after creation

**PgBouncer/RDS Proxy compatibility:**

v3 issues `SET search_path` on every tenant switch (per request). v4 eliminates per-switch `SET` entirely — the `schema_search_path` is baked into the connection config, so tenant switching is a pool lookup, not a SQL command.

However, Rails' `PostgreSQLAdapter#configure_connection` still issues a one-time `SET search_path` when establishing each new connection. This means:

- **Without PgBouncer**: No issue. Connections are long-lived; the `SET` happens once at creation.
- **With PgBouncer in session mode**: No issue. Session-pinned connections are expected.
- **With PgBouncer in transaction mode**: **UNSAFE unless PgBouncer tracks `search_path` — silent cross-tenant reads**, not merely session pinning. The establishment `SET` lands on an arbitrary backend; with tenants multiplexed onto shared backends the last `SET` wins for everyone, and a client silently receives another tenant's rows. The only safe configurations are `session` mode, or `transaction` mode on **PostgreSQL 18+** with `search_path` tracked (by default from PgBouncer 1.26.0, via `track_extra_parameters = IntervalStyle,search_path` before that), and through PgBouncer 1.26.1 not for tenant names that differ only in case (pgbouncer#1644).

**Status — superseded by the W4 spike (2026-07-12).** This section previously proposed setting `search_path` via the libpq `options` connection parameter as the "preferred" fix, with `track_extra_parameters` as a fallback requiring Citus 12+. **Both claims were wrong**, and were corrected empirically in [`w4-pgbouncer-libpq-spike.md`](w4-pgbouncer-libpq-spike.md):

- **The libpq `options` approach does not work.** PgBouncer 1.25 and older *reject* the `options` startup packet (`FATAL: unsupported startup parameter in options: search_path`) unless `search_path` is already in `track_extra_parameters` — and once it is, the plain `SET` path v4 uses today is already safe and multiplexed. `options` is dominated; it buys nothing here.
- **`track_extra_parameters` is the real fix, and it no longer needs Citus.** `search_path` was not reported to clients by PostgreSQL before **version 18**; vanilla PG 18 reports it, so PgBouncer can track it. Citus 12+ backports the same reporting to older servers.
- **On PostgreSQL ≤ 17, transaction mode cannot be made safe** by any gem change or PgBouncer setting.

The adapter continues to set `schema_search_path` (see `resolve_connection_config` in `postgresql_schema_adapter.rb`), which Rails applies as one `SET` per connection establishment. That remains a real improvement over v3's per-request `SET` — it is what makes a connection ceiling and session-mode pooling practical — but it does **not** make transaction-mode pooling safe on its own. User-facing guidance: [`docs/connection-poolers.md`](../connection-poolers.md).

### Pool Resolution & Storage

Tenant pools are managed by `Apartment::PoolManager`, which wraps a `Concurrent::Map` and integrates with ActiveRecord's `ConnectionHandler`.

**Pool storage approach:** Pools are registered with ActiveRecord's `ConnectionHandler` using tenant-qualified connection specification names. This leverages Rails' built-in pool lifecycle (checkout, checkin, reaping, stat tracking) rather than reimplementing it.

```ruby
# Pseudocode: pool resolution in Apartment::Patches::ConnectionHandling
module Apartment::Patches::ConnectionHandling
  def connection_pool
    tenant = Apartment::Current.tenant
    return super if tenant.nil? || tenant == Apartment.config.default_tenant

    pool_key = "#{connection_specification_name}[#{tenant}]"

    Apartment.pool_manager.fetch_or_create(pool_key) do
      config = Apartment::Tenant.adapter.resolve_connection_config(tenant)
      handler = ActiveRecord::Base.connection_handler
      # Register a new pool with ActiveRecord's handler using tenant-specific config
      pool_config = ActiveRecord::ConnectionAdapters::PoolConfig.new(
        ActiveRecord::Base,
        ActiveRecord::DatabaseConfigurations::HashConfig.new(
          Rails.env, pool_key, config
        ),
        :writing,
        tenant.to_sym  # Use tenant as shard identifier within AR's handler
      )
      # NOTE: This pseudocode illustrates intent. The actual implementation should
      # prefer public APIs (e.g., establish_connection with tenant-qualified config)
      # over send(:private_method) to reduce coupling to Rails internals across versions.
      handler.send(:owner_to_pool_manager, pool_key).put_pool_config(pool_config)
    end
  end
end
```

**Key design decisions:**
- `Apartment.pool_manager` uses `Concurrent::Map` for thread-safe tenant -> pool_key mapping
- Actual pool instances live inside ActiveRecord's `ConnectionHandler`, giving us free compatibility with `database_cleaner`, `strong_migrations`, and other gems that inspect `ActiveRecord::Base.connection_pool`
- When `Apartment::Current.tenant` is `nil` (e.g., during `db:migrate` with no request context), `super` is called, returning the default connection pool
- The `pool_key` format (`ClassName[tenant]`) prevents collisions with user-defined multi-db configs

### Pool Eviction Mechanics

Pool eviction uses a `Concurrent::TimerTask` (non-blocking periodic timer from the `concurrent-ruby` gem, already a Rails dependency):

```ruby
# Started in Railtie after_initialize
Apartment::PoolReaper.start(
  interval: Apartment.config.pool_idle_timeout,  # Check interval in seconds
  idle_timeout: Apartment.config.pool_idle_timeout,
  max_total: Apartment.config.max_total_connections
)
```

**Important distinction:** `Apartment::PoolReaper` evicts entire tenant pools (inter-pool eviction). ActiveRecord's built-in `ConnectionPool::Reaper` reaps idle connections within a single pool (intra-pool reaping). These are complementary — AR's reaper handles connection-level cleanup; Apartment's handles tenant-pool-level cleanup.

**Eviction behavior:**
- The reaper runs on a background thread at `pool_idle_timeout` intervals
- For each tenant pool, checks `last_accessed` timestamp
- Pools idle beyond `pool_idle_timeout` are disconnected and removed from both `Apartment.pool_manager` and ActiveRecord's `ConnectionHandler`
- If `max_total_connections` is set and exceeded, LRU eviction removes the least-recently-accessed pools until under the limit
- The default tenant pool is never evicted

**Interaction with forking servers (Puma, Unicorn):**
- The reaper timer is NOT started during `preload_app` / before fork
- Railtie registers an `on_worker_boot` callback that starts the reaper in each forked worker
- Each worker's `Concurrent::Map` starts empty (pools are re-created lazily after fork)
- ActiveRecord's own `clear_all_connections!` on fork is respected

**Graceful shutdown:**
- `Apartment::PoolReaper.stop` is registered as an `at_exit` hook
- Cancels the timer and disconnects all tenant pools cleanly

### Pool Sizing & Eviction

With 600+ tenants, naive pool-per-tenant would exhaust database connections. Smart pool management keeps it bounded:

| Config | Default | Purpose |
|--------|---------|---------|
| `tenant_pool_size` | `5` | Connections per tenant pool (matches Rails default) |
| `pool_idle_timeout` | `300` | Seconds before idle pool connections are reclaimed |
| `max_total_connections` | `nil` | Optional hard cap; LRU-evicts when exceeded |

**Steady state for a 5-thread Puma worker:**
- Active connections at any instant: 5 (one per thread, one tenant each)
- Cached idle connections: proportional to recently-accessed tenants
- With 60-300s eviction, only "hot" tenants maintain pools

**Example: 600 tenants, 10 Puma workers, 5 threads each:**
- If ~50 tenants are hot per worker in a given minute: ~50 pools × 1-2 active connections ≈ 50-100 connections per worker
- Across fleet: ~500-1000 total connections (well within typical `max_connections` budgets)

### Pool Observability

```ruby
Apartment::Tenant.pool_stats
# => {
#   total_pools: 47,
#   total_connections: 142,
#   active_connections: 5,
#   idle_connections: 137,
#   evictions_total: 312,
#   evictions_last_hour: 8,
#   pools_by_tenant: { "acme" => { size: 5, active: 1, idle: 4, last_accessed: ... }, ... }
# }
```

ActiveSupport::Notifications instrumentation:
```ruby
ActiveSupport::Notifications.subscribe("apartment.pool_stats") do |event|
  StatsD.gauge("apartment.total_pools", event.payload[:total_pools])
  StatsD.gauge("apartment.total_connections", event.payload[:total_connections])
end
```

Thor commands:
```bash
apartment pool:stats              # Summary
apartment pool:stats --verbose    # Per-tenant breakdown
apartment pool:evict              # Force idle pool eviction
```

### Switching API

```ruby
Apartment::Tenant.switch("acme") { ... }  # Block-scoped, guaranteed cleanup
Apartment::Tenant.switch!("acme")          # Direct switch (discouraged)
Apartment::Tenant.current                   # Reads Apartment::Current.tenant
Apartment::Tenant.reset                     # Returns to default tenant
```

`switch` sets `Apartment::Current.tenant`, looks up (or lazily creates) the pool, yields, and restores `previous_tenant` in an `ensure` block.

### Cross-Tenant Queries & Transactions

**What works:** Cross-schema queries. PostgreSQL allows `SELECT * FROM other_schema.table` regardless of the connection's `search_path`. A tenant connection can read/write excluded model tables in the `public` schema.

**What doesn't work:** Wrapping a tenant write and an excluded-model write in a single database transaction. Different pools = different connections = can't share a transaction.

**Excluded models pool ownership:** Excluded models get a dedicated, shared connection pool pinned to the default tenant. This pool is separate from the default tenant's pool in the `Concurrent::Map` — it is registered once during `Apartment::Tenant.init` via `establish_connection` on each excluded model class (same pattern as v3). The excluded models pool is never evicted. This means:
- Excluded model queries always go through the default tenant pool, regardless of `Apartment::Current.tenant`
- A tenant context and an excluded model can be used in the same request, but on different connections
- Cross-schema reads work (PostgreSQL allows `SELECT * FROM public.users` from any connection)
- Cross-pool transactions do NOT work — a tenant write and an excluded model write cannot share a database transaction

**Migration guidance for affected users (e.g., delayed_job in untenanted DB):** Writing a job record from a tenant context works because the excluded model's connection handles it independently. The trade-off is that the job insert and the tenant data change are not in the same transaction. If transactional consistency is required, users should move the job table into tenant schemas or use a two-phase approach.

## Configuration

```ruby
# config/initializers/apartment.rb
Apartment.configure do |config|
  # Required: isolation strategy
  config.tenant_strategy = :schema  # :schema, :database_name, :shard, :database_config

  # Required: callable returning current tenant list
  config.tenants_provider = -> { Company.pluck(:subdomain) }

  # Default tenant (auto-defaults to "public" for :schema strategy)
  # config.default_tenant = "public"

  # Models in shared/default tenant
  config.excluded_models = %w[User Company]

  # Schemas always in search_path (PostgreSQL only)
  # Common pattern: ["ext", "public"] for extensions in a dedicated schema
  config.persistent_schemas = %w[ext public]

  # Environment-aware tenant naming
  config.environmentify_strategy = :prepend  # :prepend, :append, or nil

  # Tenant lifecycle
  config.seed_after_create = false
  config.seed_data_file = "db/seeds/tenants.rb"

  # Pool management
  config.tenant_pool_size = 5        # Connections per tenant pool
  config.pool_idle_timeout = 300     # Seconds before idle pool eviction
  config.max_total_connections = nil  # Optional hard cap

  # Parallel migrations
  config.parallel_migration_threads = 0  # 0 = sequential
  config.parallel_strategy = :auto       # :auto (threads), :threads, :processes (opt-in)

  # Elevator (auto-inserted as middleware via middleware.use)
  # Always pass a class — Rack instantiates it with (app). Use elevator_options for config.
  config.elevator = Apartment::Elevators::Subdomain
  # For Header elevator:
  # config.elevator = Apartment::Elevators::Header
  # config.elevator_options = { header: "X-Tenant-Id", trusted: true }

  # Tenant-not-found handling — see docs/designs/elevator-tenant-validation.md
  config.tenant_not_found_handler = ->(tenant, request) {
    [404, {}, ["Tenant not found"]]
  }

  # Database-specific config blocks
  config.configure_postgres do |pg|
    pg.persistent_schemas = %w[ext public]
    pg.include_schemas_in_dump = %w[ext shared]
  end

  config.configure_mysql do |mysql|
    # MySQL-specific options
  end
end
```

**Config precedence:** Database-specific blocks (`configure_postgres`, `configure_mysql`) override top-level settings. For example, if `config.persistent_schemas = %w[public]` and `pg.persistent_schemas = %w[ext public]`, the PostgreSQL adapter uses `["ext", "public"]`. Top-level settings serve as defaults for adapters that don't have a specific block.

**Changes from v3:**

| v3 | v4 | Notes |
|----|-----|-------|
| `tenant_names` (array or callable) | `tenants_provider` (must be callable) | Stricter interface |
| `use_schemas = true` | `tenant_strategy = :schema` | Explicit, covers all four strategies |
| `prepend_environment` / `append_environment` | `environmentify_strategy = :prepend` | Single setting |
| `current_tenant` | `current` | API cleanup |
| `reset!` | `reset` | API cleanup |
| N/A | `tenant_pool_size`, `pool_idle_timeout` | New pool management |
| N/A | `config.elevator = ...` | Auto-insertion (was manual middleware.use) |
| N/A | `tenant_not_found_handler` | Configurable error handling |
| N/A | `pg.include_schemas_in_dump` | Addresses #303 |

## Adapters

### Hierarchy

```
Apartment::Adapters::AbstractAdapter
  +-- PostgreSQLSchemaAdapter     (:schema + postgresql)
  +-- PostgreSQLDatabaseAdapter   (:database_name + postgresql)
  +-- MySQL2Adapter               (:database_name + mysql2)
  +-- TrilogyAdapter              (:database_name + trilogy)
  +-- SQLite3Adapter              (:database_name + sqlite3)
```

JDBC adapters dropped (negligible JRuby usage, high maintenance). PostGIS adapter dropped (users should use the PostgreSQL adapters with PostGIS-enabled connections; the adapters handle isolation the same way).

**Strategy x Database matrix:**

| Strategy | PostgreSQL | MySQL | SQLite |
|----------|-----------|-------|--------|
| `:schema` | PostgreSQLSchemaAdapter | N/A | N/A |
| `:database_name` | PostgreSQLDatabaseAdapter | MySQL2Adapter / TrilogyAdapter | SQLite3Adapter |
| `:shard` | delegates to Rails `connected_to` | same | same |
| `:database_config` | full config override per tenant | same | same |

Adapter selection is automatic based on `tenant_strategy` + the database adapter detected from `database.yml`. The `:schema` strategy is only valid with PostgreSQL — using it with MySQL or SQLite raises `ConfigurationError` at boot.

**Why PostgreSQL supports both strategies:** Schema-per-tenant (`:schema`) is the primary and recommended path — fast switching, shared connection pool benefits, and `persistent_schemas` for extensions. Database-per-tenant (`:database_name`) provides stronger isolation boundaries: separate `pg_dump` per tenant, independent extensions, and full database-level access control. Use database-per-tenant when regulatory or security requirements demand complete isolation.

The `:shard` and `:database_config` strategies reuse the same adapter classes but with different `resolve_connection_config` implementations.

### AbstractAdapter

Responsibilities:
- `create(tenant)` — create schema/database, run migrations, optionally seed
- `drop(tenant)` — drop schema/database, remove cached pool
- `switch(tenant, &block)` — set `Current.tenant`, resolve pool, yield, restore
- `switch!(tenant)` — direct switch without block
- `reset` — switch to default tenant
- `migrate(tenant, version)` — run migrations within tenant's pool
- `seed(tenant)` — run seeds within tenant context

Callbacks via `ActiveSupport::Callbacks` on `:create` and `:switch` (same as v3).

### PostgreSQLSchemaAdapter

Primary strategy. Pool config sets `schema_search_path` at connection creation time.

```ruby
def resolve_connection_config(tenant)
  base_config.merge(
    schema_search_path: [tenant, *persistent_schemas].map { |s| %("#{s}") }.join(",")
  )
end
```

Handles:
- Schema creation/dropping via `CREATE SCHEMA` / `DROP SCHEMA CASCADE`
- Extension availability via `persistent_schemas` (e.g., `["ext", "public"]` ensures `pgcrypto`, `uuid-ossp` etc. are accessible in tenant schemas — addresses #321)
- Rails 8.1 schema dump patch: strips `public.` prefix when loading structure into tenant schemas (#341)
- Excluded model table names prefixed: `public.users`

### PostgreSQLDatabaseAdapter

Database-per-tenant on PostgreSQL. Same pool-per-tenant model, but varies `database` instead of `schema_search_path`.

```ruby
def resolve_connection_config(tenant)
  base_config.merge(database: tenant_database_name(tenant))
end
```

Handles:
- Database creation/dropping via `CREATE DATABASE` / `DROP DATABASE`
- Each tenant has fully independent schemas, extensions, and access control
- Excluded model table names reference the default database: `default_db.users`

Trade-offs vs schema adapter:
- (+) Stronger isolation (separate `pg_dump`, independent extensions, database-level `GRANT`)
- (+) No `search_path` concerns — each database is self-contained
- (-) Slower switching (new connection per database vs search_path change)
- (-) Cannot cross-query between tenants (no `other_schema.table` access)
- (-) Higher connection count (one pool per database, not shared)

### MySQL2Adapter / TrilogyAdapter

Pool config sets `database` at connection creation time.

```ruby
def resolve_connection_config(tenant)
  base_config.merge(database: tenant_database_name(tenant))
end
```

Excluded model table names prefixed: `default_db.users`.

### SQLite3Adapter

File-per-tenant isolation. Development/testing use case.

## Elevators (Middleware)

### Strategies

```
Apartment::Elevators::Generic        # Base class
  +-- Subdomain                      # tenant from subdomain (PublicSuffix)
  +-- FirstSubdomain                 # first segment of nested subdomains
  +-- Domain                         # domain minus TLD
  +-- Host                           # full hostname
  +-- HostHash                       # hostname -> tenant lookup table
  +-- Header                         # tenant from trusted HTTP header (NEW)
```

### Base Pattern

```ruby
class Generic
  def initialize(app, processor = nil)
    @app = app
    @processor = processor || method(:parse_tenant_name)
  end

  def call(env)
    request = Rack::Request.new(env)
    tenant = @processor.call(request)

    if tenant
      Apartment::Tenant.switch(tenant) { @app.call(env) }
    else
      @app.call(env)
    end
  end
end
```

Exception-safe by design — `switch` block guarantees cleanup.

### Header Elevator (New)

For infrastructure that injects tenant identity at the edge (CloudFront, Nginx, API gateway).

```ruby
config.elevator = Apartment::Elevators::Header
config.elevator_options = { header: "X-Tenant-Id", trusted: true }
```

Security model:
- `trusted: false` (default): logs a prominent warning at boot — "Header-based tenant resolution trusts the client to provide the correct tenant. Only use this when the header is injected by trusted infrastructure (CDN, reverse proxy) that strips client-supplied values."
- `trusted: true`: warning suppressed; developer has acknowledged the trust model
- Missing header: falls through to default tenant (same as other elevators returning nil)

**Example pattern:** A CloudFront or Nginx edge function strips any client-injected `X-Tenant-Id` header, then sets it only from a trusted lookup (KVS, database, config). The app can trust the header because it can only arrive through the trusted edge layer.

## Job Middleware

### Core Mechanism

`Apartment::Current.tenant` propagated via `ActiveSupport::CurrentAttributes`.

### Sidekiq (7+)

Sidekiq natively serializes/restores `CurrentAttributes`. Apartment ships a server middleware that reads the restored value and establishes the pool context:

```ruby
class Apartment::Jobs::SidekiqMiddleware
  def call(worker, job, queue)
    tenant = Apartment::Current.tenant
    if tenant
      Apartment::Tenant.switch(tenant) { yield }
    else
      yield
    end
  end
end
```

Auto-registered via Railtie if Sidekiq is detected. No Sidekiq version constraint declared — works on 7+ and 8+.

### SolidQueue

Natively propagates `CurrentAttributes`. Same pattern — hook reads `Apartment::Current.tenant` and establishes pool context.

### ActiveJob (Generic Fallback)

For job backends that don't support `CurrentAttributes` natively, an `around_perform` callback serializes tenant into job metadata:

```ruby
# In ApplicationJob:
include Apartment::Jobs::ActiveJobExtension
```

### Custom Integrations

Public API: `Apartment::Current.tenant` (read), `Apartment::Tenant.switch(tenant) { ... }` (establish context).

## Migrations & Rake Tasks

### Simplified Parallel Migrations

v3's 293-line parallel migration orchestration (fork-vs-thread detection, advisory lock management, connection pool clearing) is simplified because pool-per-tenant eliminates connection contention.

**What's gone:**
- Advisory lock management (each pool has its own lock space)
- Connection clearing/re-establishment after fork
- Platform detection defaults to threads

**What remains:**
- `parallel_strategy: :auto` resolves to `:threads` (default)
- `parallel_strategy: :processes` available as opt-in for Linux deployments with CPU-heavy migrations
- `Result` struct with per-tenant success/failure tracking
- `display_summary` showing succeeded/failed counts
- Schema dump after migration from canonical default tenant

### Multi-Database Rake Task Enhancement

Carried from v3.4.1. Detects Rails multi-database configs and auto-enhances namespaced tasks:
- `db:migrate:primary` -> `apartment:migrate`
- `db:rollback:primary` -> `apartment:rollback`
- `db:seed:primary` -> `apartment:seed`

Only enhances databases with `database_tasks: true` and `replica: false`.

### Thor CLI (Primary Interface)

```bash
apartment create                  # Create all tenants
apartment create acme             # Create specific tenant
apartment drop acme               # Drop specific tenant
apartment migrate                 # Migrate all tenants
apartment migrate acme            # Migrate specific tenant
apartment rollback --steps=2      # Rollback all tenants
apartment seed                    # Seed all tenants
apartment list                    # List all tenants
apartment current                 # Show current tenant
apartment pool:stats              # Pool usage summary
apartment pool:stats --verbose    # Per-tenant breakdown
apartment pool:evict              # Force idle pool eviction
```

The `apartment` command is made available via a binstub generated by `rails generate apartment:install` (creates `bin/apartment`) or by adding `ros-apartment` to the `Gemfile` (Thor auto-discovers the CLI via the gem's `lib/apartment/cli.rb`).

### Rake Tasks (Thin Wrappers)

Rake tasks delegate to Thor commands for backward compatibility:

```ruby
namespace :apartment do
  task migrate: :environment do
    Apartment::CLI.new.migrate
  end
end
```

## Rails Integration (Railtie)

```ruby
class Apartment::Railtie < Rails::Railtie
  # NOTE on hook choice: this runs as `config.after_initialize`, NOT as a
  # named `initializer`, but `after_initialize` alone does not order the read
  # after Rails'. AS's `active_support.isolation_level` initializer applies
  # `app.config.active_support.isolation_level` in an `after_initialize` hook
  # of its own, registered during boot, while this Railtie's hook is
  # registered when the gem loads, so it runs first and the live
  # `ActiveSupport::IsolatedExecutionState.isolation_level` still reads
  # :thread in an app that set :fiber. The predicate therefore reads the
  # app's config first and falls back to the live level only when the app
  # sets none (Rails' hook then leaves the level alone).
  config.after_initialize do |app|
    next unless Apartment.config

    Apartment.validate_config!  # Fail fast: tenant_strategy required, tenants_provider must be callable

    # Warn if isolation_level is :thread — v4's fiber-safety design assumes
    # :fiber. Note that Rails' actual default is :thread (no load_defaults
    # flips it; `activesupport-8.1.3/lib/active_support/isolated_execution_state.rb:74`),
    # so this warning fires for unconfigured apps; users opt in explicitly via
    # `config.active_support.isolation_level = :fiber`. The warning is about
    # fiber-aware servers (Falcon-style) and manually scheduled fibers within
    # one thread; it does NOT make thread-based load_async tenant-aware.
    # Worker threads in an opt-in async-query executor never see Current.tenant
    # regardless of isolation_level — the SQL path stays correct via
    # FutureResult's captured pool. See "Async query correctness" above.
    #
    # ActionController::Live: Apartment v4 resolves the :fiber-vs-Thread
    # share_with mismatch by prepending Live#process with
    # Apartment::Patches::LiveTenantPropagation. Backports rails/rails#56902.
    # See docs/designs/rails-boundary-tenancy.md.
    level = app.config.active_support.isolation_level ||
            ActiveSupport::IsolatedExecutionState.isolation_level
    if level == :thread
      Rails.logger.warn "[Apartment] ActiveSupport::IsolatedExecutionState.isolation_level " \
        "is :thread. v4 recommends :fiber for fiber-aware concurrency. Set " \
        "`config.active_support.isolation_level = :fiber` in your application config."
    end
  end

  initializer "apartment.process_excluded_models", after: :load_config_initializers do
    config.to_prepare do
      Apartment::Tenant.init  # Process excluded models, establish default pools
    end
  end

  initializer "apartment.middleware" do |app|
    if Apartment.config.elevator
      opts = Apartment.config.elevator_options || {}
      app.middleware.use Apartment.config.elevator, **opts
    end
  end

  initializer "apartment.job_middleware" do
    if defined?(Sidekiq)
      Sidekiq.configure_server do |config|
        config.server_middleware do |chain|
          chain.add Apartment::Jobs::SidekiqMiddleware
        end
      end
    end
  end

  initializer "apartment.current_attributes" do
    ActiveSupport.on_load(:active_record) do
      Apartment::Current  # Ensure loaded for propagation
    end
  end

  rake_tasks do
    load "apartment/tasks.rb"
  end
end
```

### ActiveRecord Patches

Minimal surface via `prepend` (not v3's `alias_method` chains):

```ruby
ActiveSupport.on_load(:active_record) do
  ActiveRecord::Base.prepend Apartment::Patches::ConnectionHandling
end
```

Patched methods:
- `connection_pool` — returns tenant-specific pool based on `Apartment::Current.tenant`
- `retrieve_connection` — tenant-aware connection checkout
- `establish_connection` — tenant-aware pool creation

Everything else delegates to Rails' native behavior.

### Rails 8.1 Schema Dumper Patch

Addresses #341. When loading `schema.rb` into a tenant schema, strips `public.` prefix from table names so tables are created in the tenant's schema rather than `public`.

Configurable `include_schemas_in_dump` for users who need non-tenant schemas (shared, analytics, extensions) in their schema dump (#303).

## Error Handling

### Exception Hierarchy

```
Apartment::ApartmentError               # Base class
  +-- Apartment::TenantNotFound         # Tenant doesn't exist
  +-- Apartment::TenantExists           # Tenant already exists (on create)
  +-- Apartment::AdapterNotFound        # Invalid tenant_strategy
  +-- Apartment::ConfigurationError     # Missing/invalid config (tenant_strategy, tenants_provider)
  +-- Apartment::PoolExhausted          # max_total_connections exceeded, eviction couldn't free pools
  +-- Apartment::SchemaLoadError        # Failed to load schema into tenant (migration/structure issue)
```

### tenants_provider Error Handling

`tenants_provider` is called at runtime (tenant creation, migration, listing). Failure modes:

- **Database unavailable / table doesn't exist**: Rescued with `ActiveRecord::StatementInvalid` and `ActiveRecord::NoDatabaseError`. Returns empty array. Logs warning. This matches v3's behavior and allows the app to boot even if the tenants table hasn't been migrated yet.
- **Returns non-array**: `ConfigurationError` raised at call time.
- **Stale data**: Not cached by default. Each call hits the callable fresh. Users who want caching should implement it in their callable (e.g., `Rails.cache.fetch`).

### Pool Error Handling

- **Connection checkout timeout** within a tenant pool: ActiveRecord's `ConnectionTimeoutError` propagates unmodified. Users tune via `tenant_pool_size` or `checkout_timeout`.
- **Pool creation failure** (e.g., database connection refused): `ActiveRecord::ConnectionNotEstablished` propagates. The pool is NOT cached in the `Concurrent::Map` on failure, so the next access retries.
- **`max_total_connections` exceeded**: LRU eviction runs. If no pools can be evicted (all active), raises `Apartment::PoolExhausted`.

### Elevator Error Handling

- **Tenant not found** (elevator resolves a tenant name that is not a real tenant): the elevator validates the resolved name via `config.tenant_validator` (a built-in in-process validator by default) before switching. An unknown tenant is routed through `config.tenant_not_found_handler` if configured, otherwise `Apartment::TenantNotFound` is raised and the railtie maps it to a 404. See `docs/designs/elevator-tenant-validation.md`.
- **Elevator raises**: Exception propagates to Rack error handling. No tenant context is set.

## Generator

`rails generate apartment:install` creates `config/initializers/apartment.rb` with annotated defaults. Carried forward from v3 with updated config keys.

```bash
rails generate apartment:install
# Creates config/initializers/apartment.rb with v4 config template
```

## Backward Compatibility with apartment-sidekiq

The upgrade guide (step 6) notes removing the `apartment-sidekiq` gem. Additional handling:

- **Detection**: If `Apartment::Sidekiq` (from the old gem) is defined at boot, v4 logs a warning: "apartment-sidekiq is not needed with Apartment 4.x. Built-in Sidekiq middleware handles tenant propagation via CurrentAttributes. Remove apartment-sidekiq from your Gemfile."
- **Job format compatibility**: Jobs enqueued with v3 + `apartment-sidekiq` store the tenant in `job["apartment"]`. v4's Sidekiq middleware checks for this key as a fallback if `Apartment::Current.tenant` is nil, enabling zero-downtime upgrades where old-format jobs are still in the queue during the transition.
- **No conflict**: If both are loaded, v4's middleware takes precedence (registered later in the chain). The old gem's middleware becomes a no-op since the tenant is already set.

## Notification Events

Events follow the ActiveSupport::Notifications `"verb.namespace"` convention. The catalog of what the gem emits, with payloads, is [docs/observability.md](../observability.md#event-catalog); it is the only list kept current.

Two events this design listed were never built. Nothing is emitted per tenant switch (`switch.apartment`): a v4 switch is an assignment to `Apartment::Current`. Code that needs to act on a switch sets a `:switch` callback, which runs on every change of tenant ([Callbacks](../../README.md#callbacks)). There is no periodic `pool_stats.apartment` either: pool counts come from `PoolManager#stats` and the gauges `Apartment::PoolObserver` samples.

## Testing Strategy

### Test Structure

```
spec/
  unit/
    config_spec.rb
    current_spec.rb
    tenant_spec.rb
    adapters/
      abstract_adapter_spec.rb
      postgresql_adapter_spec.rb
      mysql2_adapter_spec.rb
      trilogy_adapter_spec.rb
    elevators/
      subdomain_spec.rb
      first_subdomain_spec.rb
      domain_spec.rb
      host_spec.rb
      host_hash_spec.rb
      header_spec.rb
    jobs/
      sidekiq_middleware_spec.rb
      solid_queue_spec.rb
      active_job_extension_spec.rb
    migrator_spec.rb
    tasks/
      task_helper_spec.rb
      schema_dumper_spec.rb
      rake_task_enhancer_spec.rb
    cli_spec.rb
    pool_manager_spec.rb
  integration/
    connection_pool_isolation_spec.rb
    thread_safety_spec.rb
    fiber_safety_spec.rb
    request_lifecycle_spec.rb
    migration_spec.rb
    excluded_models_spec.rb
  stress/
    rapid_switching_spec.rb
    concurrent_access_spec.rb
    memory_stability_spec.rb
    pool_eviction_spec.rb
  dummy/
    # Minimal Rails app for integration tests
```

### CI Matrix

**Appraisals:**
- Rails 8.1 + PostgreSQL
- Rails 8.1 + MySQL
- Rails 8.1 + SQLite3
- Rails 8.1 + PostgreSQL
- Rails 8.1 + MySQL
- Rails 8.1 + SQLite3

**Ruby:** 3.3 and 3.4

**Database selection:** `DB=postgresql rspec` (or `mysql`, `sqlite3`) — same env var as v3 for contributor continuity.

## Upgrade Path

### v3.5.0 (Deprecation Bridge)

Final v3.x release with deprecation warnings pointing to v4 equivalents:

```ruby
config.tenant_names = [...]
# => DEPRECATION: tenant_names is removed in Apartment 4.0.
#    Use tenants_provider with a callable instead.

config.use_schemas = true
# => DEPRECATION: use_schemas is removed in Apartment 4.0.
#    Use tenant_strategy = :schema instead.

Apartment::Tenant.current_tenant
# => DEPRECATION: current_tenant is removed in Apartment 4.0. Use .current instead.

Apartment::Tenant.reset!
# => DEPRECATION: reset! is removed in Apartment 4.0. Use .reset instead.
```

### v4.0.0 Upgrade Guide

Checklist format in `docs/upgrading-to-v4.md`:

1. **Prerequisites**: Ruby 3.3+, Rails 8.1+
2. **Configuration migration**: v3 -> v4 config key mapping table
3. **API changes**: `current_tenant` -> `current`, `reset!` -> `reset`, `tenant_names` -> `tenants_provider`
4. **Initializer rewrite**: example v3 initializer -> equivalent v4 initializer
5. **Elevator changes**: same classes, optional `config.elevator` auto-insertion
6. **Job middleware**: remove `apartment-sidekiq` gem, built-in now
7. **Rake -> Thor**: `rake apartment:migrate` still works, `apartment migrate` preferred
8. **Excluded models**: no change required
9. **Test updates**: helpers referencing v3 internals

No compatibility shims in v4 — clean break.

**Gem naming:** stays `ros-apartment`. Version jump 3.5 -> 4.0 signals the break.

## Open Issues Resolution

| Issue | Status in v4 |
|-------|-------------|
| #302 PgBouncer/RDS Proxy session pinning | Improved: the per-*switch* `SET` is eliminated — v4 sets `schema_search_path` once per pooled connection at establishment, not on every request switch. Full unpinning via the libpq `options` path is documented but **not yet implemented** (the adapter still sets `schema_search_path`, which Rails applies as a `SET`), so a connection that runs that `SET` can still pin once. See PgBouncer section. |
| #239 Concurrency in specs | Solved: `CurrentAttributes` provides fiber isolation; per-tenant pools eliminate the shared `Thread.current` slot the v3 design depended on |
| #199 `load_async` ignores tenant | Improved: when the user opts into `async_query_executor`, `FutureResult` captures the tenant pool at schedule time. Default config runs `load_async` synchronously. Consumer-fiber access (preload, `after_find` callbacks, lazy assoc, nested-async) must stay inside the same `Tenant.switch`. `eager_load` is worker-safe (folds into main query). See "Async query correctness" |
| #304 ActionController::Live | Resolved via Bucket 1 (prepend `Live#process` with `Apartment::Patches::LiveTenantPropagation`, backporting rails/rails#56902). See `docs/designs/rails-boundary-tenancy.md` § Worked example: ActionController::Live. Works on Rails 8.1.x under both `:thread` and `:fiber` isolation. |
| #323 Connection leaks under load | Solved: pools cached in `Concurrent::Map`, lazy creation, eviction |
| #341 Rails 8.1 `public.` prefix | Solved: schema dumper patch strips prefix for tenant loading |
| #303 Missing `create_schema` in schema.rb | Addressed: v4 drops the v3 suppression patch (#276), so Rails' native `create_schema` dumping for non-tenant schemas applies unmodified. `include_schemas_in_dump` is an *additional* Rails 8.1+ knob that keeps listed schemas' tables schema-qualified in the dump. |
| #321 `gen_random_uuid()` not found | Addressed: install the extension into a schema listed in `persistent_schemas` (opt-in; defaults to `[]`) so it stays on every tenant's search_path — or install into `pg_catalog`, or use PG 13+ where `gen_random_uuid` is in core. Not an automatic default. |
| #339 Ruby 3.3 SyntaxError | Non-issue: fresh codebase, no anonymous block forwarding in nested contexts |
| #314 ActiveStorage multitenancy | Out of scope: document patterns, potential companion gem |

## Out of Scope

- **ActiveStorage integration**: Document patterns, potential `apartment-activestorage` companion gem
- **Rails `connects_to` wrapper for excluded models**: May add in v4.1+
- **Rails 8.2+ support**: Added as Rails releases
- **JDBC adapters**: Dropped; can return in 4.x if demand exists
- **Automatic shard swapping middleware**: Rails doesn't support this natively; users handle via custom middleware or `around_action`
