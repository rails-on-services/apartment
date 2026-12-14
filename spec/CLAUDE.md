# spec/ - Apartment Test Suite

> **Note**: v4 unit tests live in `spec/unit/` (585 specs). v4 integration tests live in `spec/integration/v4/` (39 specs across SQLite/PostgreSQL/MySQL: switching, lifecycle, excluded models, edge cases, stress/concurrency, PG schemas, MySQL databases). Request lifecycle tests in `spec/integration/v4/request_lifecycle_spec.rb` exercise the full elevator-to-response flow through a dummy Rails app. Scenario-based YAML configs in `spec/integration/v4/scenarios/` define per-engine database settings. Integration tests use a ConnectionHandler swap for hermetic isolation (no cross-test pool leakage). Coverage via SimpleCov (opt-in: `COVERAGE=1`) and profiling via TestProf (`FPROF=1`, `EVENT_PROF=`). Run unit tests with `bundle exec rspec spec/unit/`. Run integration tests with `bundle exec appraisal rails-8.1-sqlite3 rspec spec/integration/v4/` (SQLite), `DATABASE_ENGINE=postgresql bundle exec appraisal rails-8.1-postgresql rspec spec/integration/v4/` (PG), or `DATABASE_ENGINE=mysql bundle exec appraisal rails-8.1-mysql2 rspec spec/integration/v4/` (MySQL).

This directory contains the test suite for Apartment, covering adapters, elevators, configuration, and integration scenarios.

## Directory Structure

```
spec/
├── apartment/             # Core module specs
├── config/                # Database configuration for tests
├── dummy/                 # Rails dummy app for integration testing
├── dummy_engine/          # Rails engine for testing engine integration
├── examples/              # Shared example groups for adapter testing
├── integration/
│   └── v4/                # Full-stack integration tests
│       └── scenarios/     # YAML scenario configs (postgresql_schema, postgresql_database, mysql_database, sqlite_file)
├── schemas/               # Test schema fixtures
├── shared_examples/       # Reusable RSpec shared examples
├── support/               # Test helpers and configuration
├── unit/                  # Unit tests (elevators, adapters, config, tenant_name_validator)
├── apartment_spec.rb      # Main Apartment module specs
├── spec_helper.rb         # RSpec configuration
└── tenant_spec.rb         # Apartment::Tenant public API specs
```

## Test Organization

### Adapter Tests (spec/unit/)

**Purpose**: Test database-specific tenant operations (unit level, no real DB required)

**Files** (under `spec/unit/`):
- `adapters/abstract_adapter_spec.rb` - Shared adapter behavior, callbacks, lifecycle
- `adapters/postgresql_schema_adapter_spec.rb` - PostgreSQL schema isolation
- `adapters/postgresql_database_adapter_spec.rb` - PostgreSQL database isolation
- `adapters/mysql2_adapter_spec.rb` - MySQL database isolation
- `adapters/sqlite3_adapter_spec.rb` - SQLite file isolation
- `concerns/model_spec.rb` - Apartment::Model concern (pin_tenant, apartment_pinned?, inheritance)
- `patches/connection_handling_spec.rb` - ConnectionHandling patch (tenant pool routing, pinned model bypass, role keying)

**Integration adapter tests**: `spec/integration/v4/` (requires real databases)

**See**: `spec/unit/` for unit test implementations, `spec/integration/v4/` for full-stack tests.

### Elevator Tests (spec/unit/elevators/)

**Purpose**: Test Rack middleware tenant detection (7 spec files, v4 constructor keyword args)

**Files**:
- `generic_spec.rb` - Base elevator with Proc
- `subdomain_spec.rb` - Subdomain-based switching
- `first_subdomain_spec.rb` - First subdomain extraction
- `domain_spec.rb` - Domain-based switching
- `host_spec.rb` - Full hostname switching
- `host_hash_spec.rb` - Hash-based tenant mapping
- `header_spec.rb` - HTTP header-based switching (new in v4)

**What's tested**:
- Tenant name parsing from requests
- Exclusion logic
- Middleware integration
- Error handling

**See**: `spec/unit/elevators/` for test implementations.

### Integration Tests (spec/integration/)

**Purpose**: Full-stack scenarios with real database operations

**What's tested**:
- Complete request → response flows
- Middleware + adapter interaction
- Multi-tenant data isolation
- Concurrent tenant access
- Migration scenarios

**See**: `spec/integration/v4/` for test implementations.

### Dummy App (spec/dummy/)

**Purpose**: Minimal Rails app for integration testing

**Contents**:
- Rails application structure
- Models: User, Company (excluded model)
- Migrations
- Seeds
- Configuration

**Usage**: Tests run within this Rails context to verify real-world behavior.

## Test Configuration

### spec_helper.rb

**Responsibilities**:
- RSpec configuration
- Database setup/teardown
- Test database selection (PostgreSQL, MySQL, SQLite)
- Shared helper loading
- Apartment configuration for tests

**See**: `spec/spec_helper.rb` for complete configuration.

### Coverage (SimpleCov)

Opt-in via `COVERAGE=1 bundle exec rspec spec/unit/`. Reports to `coverage/` (gitignored). Groups: Adapters, Patches, Config, Core. Minimum 80%.

### Profiling (TestProf)

`FPROF=1` for flamegraph profiling. `EVENT_PROF=sql.active_record` for SQL event profiling. No `let_it_be`/`before_all` usage yet — add where profiling shows benefit.

### Database Configuration (spec/config/)

**Files**:
- `database.yml` - Multi-database configuration
- Environment-specific configs

**Databases supported**:
- PostgreSQL (default)
- MySQL
- SQLite

**Selection**: Via `DB` environment variable (`DB=postgresql`, `DB=mysql`, `DB=sqlite3`)

### CI hard-fail flags for self-required deps

Some specs self-require a heavy dep in a `begin/rescue LoadError` so they skip gracefully when the dep isn't loadable. The risk: if the targeted CI job's bundle silently loses the dep, the spec keeps skipping and covers nothing. Six `*_REQUIRED` env vars turn that skip into a hard failure in the job that's *supposed* to load the dep:

- `RSPEC_RAILS_REQUIRED=1` — `spec/unit/rspec_rails_lifecycle_spec.rb` (needs rspec-rails)
- `RAILTIE_SPEC_REQUIRED=1` — `spec/unit/railtie_spec.rb` (needs rails + apartment/railtie)
- `REQUEST_LIFECYCLE_REQUIRED=1` — `spec/integration/v4/request_lifecycle_spec.rb` (needs the dummy app)
- `PGBOUNCER_REQUIRED=1` — `spec/integration/v4/pgbouncer_spec.rb` (needs the two PgBouncer instances the `pgbouncer` CI job starts, via `PGBOUNCER_SAFE_PORT` / `PGBOUNCER_UNSAFE_PORT`). The stakes here are among the highest: this spec asserts *tenant isolation* through a transaction-mode pooler, so a silent skip reporting green is precisely the outcome it exists to prevent.
- `CONNECTION_HANDLING_REQUIRED=1` — `spec/unit/patches/connection_handling_spec.rb` (needs real ActiveRecord plus the `sqlite3` gem; the `unit` CI job's `BUNDLE_GEMFILE` is a sqlite3 appraisal, so it has them). Every example in the file pends in the default driverless bundle, including the ones holding `#connection_pool`'s rescue boundary to the tenant path — the hottest path in the gem — so a bundle that quietly lost sqlite3 would report green while covering none of it.
- `ACTIVE_JOB_REQUIRED=1` — `spec/unit/jobs/active_job_extension_spec.rb` and `spec/integration/v4/active_job_tenant_propagation_spec.rb` (need `activejob`, which is not a gemspec dependency; the `unit` and integration CI jobs' Rails appraisals carry it). The plain bundle skips the file, so without the flag a bundle that lost Active Job would report the job tenant extension covered when nothing ran. `spec/support/active_job_support.rb` reproduces the executor hooks a booted Rails app installs around `ActiveJob::Base.execute`, so these specs exercise the "no executor active" path without booting an application.
- `PG_UNIT_REQUIRED=1` — `spec/unit/transaction_taint_spec.rb` (needs the `pg` gem to name `PG::PQTRANS_*`), `spec/unit/patches/postgresql_sequence_name_spec.rb` (needs `PostgreSQL::Utils`), `spec/unit/patches/postgresql_type_map_spec.rb` (needs the real `HashLookupTypeMap` and the adapter file) and the `.apply!` example in `spec/unit/schema_dumper_patch_spec.rb` (needs `PostgreSQL::SchemaDumper`). These are PostgreSQL-only, so they skip in the default driverless unit bundle and run under the PostgreSQL appraisals. Two traps here, both found by audit. First, the `unit` CI job's `BUNDLE_GEMFILE` is a **sqlite3** appraisal and the `postgresql` job used to run only `spec/integration/v4/`, so nothing in CI ever executed these — the flag was documented but set nowhere. The `postgresql` job now has a `Run PG-gated unit specs` step that sets it. Second, having `pg` in the bundle is **not** enough: AR requires the PostgreSQL adapter file lazily, when something opens a PG connection, and the unit suite never does. A spec needing `ActiveRecord::ConnectionAdapters::PostgreSQL::*` must `require('active_record/connection_adapters/postgresql_adapter')` itself, or its `defined?` guard is false even under a postgresql appraisal — which is how `schema_dumper_patch_spec`'s `.apply!` example passed while asserting nothing on all fourteen matrix lanes.

Pattern: `begin require('<dep>'); rescue LoadError => e; raise if ENV['<FLAG>']; warn '...'; ... end`. CI's relevant job sets the flag; everywhere else the skip remains graceful. When adding a new self-required spec, mirror this idiom and add the flag here so the convention stays discoverable.

## Shared Examples (spec/examples/)

**Why shared examples?**: Apartment promises a unified API regardless of database. Without shared examples, behavior could diverge between PostgreSQL and MySQL implementations.

**How they enforce contracts**: Each adapter must pass identical tests. If PostgreSQL adapter can create/switch/drop tenants, MySQL adapter must too. Prevents "works on PostgreSQL but breaks on MySQL" scenarios.

**Files**:
- `adapter_examples.rb` - Common adapter behavior
- `schema_examples.rb` - Schema import/export
- `seed_examples.rb` - Seed data handling

**Trade-off**: More test code to maintain, but ensures cross-database compatibility.

**See**: `spec/examples/` for shared example implementations.

## Support Files (spec/support/)

Test utility modules for tenant creation/cleanup, database-specific helpers, and common test patterns.

**See**: `spec/support/` for helper implementations.

## Test Architecture Decisions

**Why database-specific test suites?**: Each adapter has fundamentally different isolation mechanisms (PostgreSQL schemas vs MySQL databases vs SQLite files). Testing all adapters against shared examples ensures consistent behavior across implementations.

**Why `DB` environment variable?**: Allows testing same codebase against different databases without changing configuration. Critical for ensuring gem works across all supported databases.

**Commands**: See README.md for specific test execution commands.

## Common Test Patterns

### Testing Tenant Isolation

Create multiple tenants, add data in one, verify it doesn't appear in others. See `spec/integration/` for isolation test examples.

### Testing Callbacks

Set callbacks on adapter, trigger tenant operations, verify callbacks execute. See `spec/unit/adapters/abstract_adapter_spec.rb`.

### Testing Error Handling

Use `expect { }.to raise_error(Apartment::TenantNotFound)` pattern for exception testing. See adapter specs for error handling examples.

### Testing Excluded Models

Configure excluded models, create data in one tenant, verify global accessibility. See `spec/apartment/` for excluded model tests.

### Testing Thread Safety

Spawn threads with different tenants, verify isolation maintained. See `spec/integration/` for thread safety patterns.

## Test Data Management

### Creating Test Tenants

Use `before` hooks to create test tenants array and `after` hooks to clean up. See `spec/support/apartment_helpers.rb` for helper patterns.

### Using Factories

Use FactoryBot within tenant switch blocks. Define factories in `spec/support/factories.rb`.

## Testing Anti-Patterns

### ❌ Not Cleaning Up Tenants

**Problem**: Leaves test tenants in database

**Fix**: Always clean up in `after` hook. See `spec_helper.rb` for cleanup patterns.

### ❌ Not Resetting Tenant Context

**Problem**: Test leaves tenant context changed

**Fix**: Use `before { Apartment::Tenant.reset }` or block-based switching. See `spec_helper.rb` for reset configuration.

### ❌ Database-Specific Tests Without Conditionals

**Problem**: PostgreSQL-only tests run on all databases

**Fix**: Use conditional tests with `if: postgresql?` guards. See `spec/unit/` and `spec/integration/v4/` for examples.

## Debugging Tests

### Enable Verbose Logging

Set `config.active_record_log = true` and configure `ActiveRecord::Base.logger`. See `spec_helper.rb` for configuration patterns.

### Inspect Tenant State

Use `Apartment::Tenant.current`, `Apartment.tenant_names`, and `Apartment::Tenant.adapter.class` for debugging.

### Database Inspection

Query `information_schema.schemata` (PostgreSQL) or `SHOW DATABASES` (MySQL) to inspect tenant state. See adapter specs for examples.

## Known Issues & Workarounds

### Issue: Tests Fail Due to Tenant Leakage

**Symptom**: Random test failures, tenants from previous tests exist

**Cause**: Inadequate cleanup in `after` hooks

**Solution**: Force cleanup in `after(:each)` hooks. Reset tenant and drop all test tenants by prefix. See `spec_helper.rb`.

### Issue: Database Connection Exhaustion

**Symptom**: Tests hang or fail with connection errors

**Cause**: Too many simultaneous tenant switches (MySQL)

**Solution**: Reduce parallelization or increase connection pool size in `spec/config/database.yml`.

### Issue: Slow Test Suite

**Symptom**: Tests take minutes to run

**Causes**: Creating/dropping tenants repeatedly, not using transactions, running full migrations

**Solutions**: Use transactional fixtures, cache test tenant creation in `before(:suite)`, share tenants for read-only tests. See `spec_helper.rb` for patterns.

### Issue: A Concurrency Spec Passes Even With The Fix Removed

**Symptom**: A spec written to prove a thread-safety fix passes against the unpatched code.

**Two causes, both found while adding `spec/integration/v4/connection_registry_spec.rb`:**

1. **Timing-based overlap never happens.** A writer loop of 500 fast operations finishes inside one scheduler slice, so the reader thread never runs concurrently. Fix: a deterministic handshake — the reader parks inside its critical section on a `Queue`, the writer runs while it sits there, then the reader is released. No `sleep`, no stress loop.
2. **The `:integration` ConnectionHandler swap does not reach spawned threads.** The `around` hook assigns `ActiveRecord::Base.connection_handler`, which lives in thread-isolated state, so a thread the example creates (or a `Migrator` worker) falls back to the *process default* handler. Any spec whose threads must share the example's handler has to tag `:stress` to opt out of the swap — which is what production looks like, one handler for all threads. Cost of opting out: AR's registry then outlives the example, so the spec must clear its own registrations in `before`/`after` and **assert** they are gone.

**Always probe non-vacuity**: run the spec with the fix neutered (e.g. `rspec -I lib -r probe.rb`, where `probe.rb` no-ops the patch's `apply!`) and confirm it fails. A concurrency spec that has never been seen to fail is decoration.

### Issue: A Spec Cannot Exercise Code Guarded By `Rails.env.local?`

**Symptom**: A guard like `return false unless defined?(Rails) && Rails.env.local?` never lets its body run, so the behavior behind it looks untestable — or worse, looks tested because the spec passes.

**Cause**: `spec/support/rails_stub.rb` returns an `ActiveSupport::StringInquirer`, which answers `foo?` with `self == 'foo'`. So `Rails.env.local?` asks "is the env named 'local'" and is always false. A real Rails app gets `ActiveSupport::EnvironmentInquirer`, whose `local?` means development-or-test.

**Effect found in practice**: `ConnectionHandling#check_pending_migrations?` was inert for the whole suite. No spec proved it fires — only that it can be switched off — and most integration specs set `check_pending_migrations = false` defensively, which hid that the default path was never exercised.

**Solution**: arm it per-example.

```ruby
allow(Rails).to(receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new('test')))
```

See `spec/integration/v4/create_pending_migration_spec.rb`. Changing the shared stub to `EnvironmentInquirer` would arm every such guard at once across the suite; treat that as its own change, not a drive-by.

### Issue: Pinned-Model Assertions Leak Across Examples

**Symptom**: A spec asserting on what `process_pinned_models` handles (the count, or which classes) passes in isolation but fails in the full suite.

**Cause**: `Apartment.pinned_models` is a process-lifetime registry. `pin_tenant` runs once — when a model's class body loads — and never re-runs, so `clear_config` deliberately keeps the registry (discarding it would strand every pinned model unprocessed after the next `configure`; the global `after { clear_config }` in `spec_helper.rb` does not reset it). Test models pinned by earlier examples therefore persist into later ones.

**Solution**: Tag count-sensitive example groups `:isolate_pinned_models` — a `spec_helper.rb` hook clears the registry before each such example. See `spec/unit/adapters/abstract_adapter_spec.rb` for the reference pattern. Most specs tolerate the leak and need no action.

## Test Coverage

Current coverage areas:
- ✅ Adapter operations (create, switch, drop)
- ✅ Elevator tenant detection
- ✅ Configuration handling
- ✅ Excluded models
- ✅ Callbacks
- ✅ Error handling
- ⚠️ Thread safety (some coverage)
- ⚠️ Migration scenarios (partial)
- ✅ Fiber safety (tested in v4 via CurrentAttributes)
- ✅ Request lifecycle (elevator->switch->response in dummy app)
- ✅ RBAC integration (role-aware connections, privilege grants, Migrator with ddl_role)
- ✅ Two-phase `tenant_privilege_policy` against real roles (`integration/v4/tenant_privilege_policy_spec.rb`): a default-privileges-only policy covers schema-imported tables, and `FOR ROLE` records the rule against the role it names rather than the role executing it. Both probed by neutering the behaviour.

Areas needing more coverage:
- Concurrent tenant access patterns
- Large-scale tenant creation (100+ tenants)
- Connection pool behavior under load
- Memory leak detection
- Performance benchmarks

## Best Practices

1. **Always clean up**: Drop test tenants in `after` hooks
2. **Reset tenant context**: Use `before { Apartment::Tenant.reset }`
3. **Use block-based switching**: Ensures automatic cleanup
4. **Isolate database-specific tests**: Use conditionals for adapter-specific behavior
5. **Mock external dependencies**: Don't hit real external services
6. **Use shared examples**: Ensure consistent adapter behavior
7. **Test error paths**: Not just happy paths
8. **Document why, not what**: Comments should explain intent

## References

- RSpec documentation: https://rspec.info/
- FactoryBot: https://github.com/thoughtbot/factory_bot
- Database Cleaner: https://github.com/DatabaseCleaner/database_cleaner
- Rack::Test: https://github.com/rack/rack-test
