# Migrator: release each tenant's connection after migrating

**Status**: designed 2026-07-21, from a deploy-time pool-pressure incident
(2026-07-20). Ships in `4.0.0.alpha10`.

## Verdict

- **The Migrator leaks a leased connection per tenant.**
  `Apartment::Tenant.switch(tenant) { }` restores `Current.tenant` on block exit
  but never checks the connection back in. In a rake process (no Rails executor to
  release on request end), each worker thread's connection to the just-migrated
  tenant's pool stays `in_use?` until end of run.
- **That leak is the deploy-flood amplifier.** A leased pool is non-evictable:
  `PoolReaper#pool_in_use?` reports it busy, so admission can't meet the cap
  (`:cap_unmet`). Finished-but-leased pools are re-scanned on every cold
  admission — 34,879 `skip_evict` + 314 `cap_unmet` in ~2 min during the
  2026-07-20 deploy.

  > **Since superseded (2026-09).** The admission scan no longer emits a
  > per-candidate `:skip_evict`; the tally arrives once per admission as
  > `:cap_unmet`'s `skipped:` payload. The `skip_evict` counts quoted here are
  > historical, and the same shape recurred at larger scale in a Sidekiq fan-out
  > — see the correction in [`pool-admission-control.md`](pool-admission-control.md).
  > The rescan itself is unchanged, and so is everything this document argues:
  > releasing the lease is still the fix.
- **Fix: release the worker's own lease after each tenant.** In `migrate_tenant`'s
  existing `ensure`, best-effort `tenant_pool&.release_connection` on the pool
  captured inside the `switch` block. Execution-context scoped — releases only the
  calling worker's lease, cannot touch another thread's active pool (the hard
  constraint). See [decisions](#decisions).
- **Targeted release, not handler-wide `clear_active_connections!(:all)`.**
  `migrate_tenant` is shared by the parallel, sequential, and single-tenant
  (`migrate_one`) paths; the latter two run on a **caller-owned** execution context
  that may hold other leases. Handler-wide `:all` would release the caller's
  unrelated connections there. Targeted per-pool release is safe on every path.
- **No per-tenant pool teardown.** Release makes the pool evictable; admission /
  the reaper / the end-of-run `evict_migration_pools` remove it. Mid-run per-tenant
  removal has a TOCTOU (another context can re-acquire the key before removal) and
  a shared-role hazard — deliberately excluded.
- **The card's acceptance was mis-stated and is corrected here.**
  `TenantPoolsLive` counts *registered* pools, not leased ones, so release alone
  does not drive that gauge to thread-count. See
  [acceptance](#acceptance-corrected).

## Mechanism

`migrate_tenant` leases a connection on the worker thread and never releases it:

```ruby
def migrate_tenant(tenant)
  Apartment::Current.migrating = true
  with_migration_role do                       # connected_to(role: migration_role)
    Apartment::Tenant.switch(tenant) do
      context = ActiveRecord::Base.connection_pool.migration_context
      # ... context.migrate leases a connection on THIS thread ...
    end
  end
ensure
  Apartment::Current.migrating = false         # connection is NEVER checked back in
end
```

`switch` only sets/restores `Current.tenant`; `with_migration_role` /
`connected_to` only swap the active role. Neither checks a connection in. Under a
web request the Rails executor releases on request end; a rake process has no such
boundary, so the lease persists to end of run.

The amplifier, in `PoolReaper`:

```ruby
def pool_in_use?(pool)
  pool.connections.any? { |c| c.in_use? || c.open_transactions.positive? }
end
# true => the pool is protected and eviction refuses it; the cap can't be met
#         => :cap_unmet, re-evaluated on every cold admission. (The timer paths
#         also emit a per-candidate :skip_evict here; the admission scan stopped
#         doing so in 2026-09 — see pool-admission-control.md.)
```

## Design

Single change, in `lib/apartment/migrator.rb`, `migrate_tenant` only:

1. Capture the tenant pool as the **first statement inside the `switch` block**
   (before the `needs_migration?` check, so the skip path is covered too), then
   **lease it eagerly**:

   ```ruby
   tenant_pool = ActiveRecord::Base.connection_pool
   tenant_pool.lease_connection
   context = tenant_pool.migration_context
   ```

   The eager lease closes a capture→lease window (see [the race](#the-capture-lease-race)):
   it keeps the pool `in_use?` for the whole method, so a parallel admission pass
   cannot evict it mid-flight, and it guarantees the release below targets the pool
   that actually holds the lease.
2. In the existing `ensure`, after `Apartment::Current.migrating = false`, call a
   best-effort private helper `release_tenant_pool_connection(tenant, tenant_pool)`.
   It `release_connection`s the captured pool, rescues any error, and `warn`s with
   the tenant name inside a nested rescue (a broken `$stderr` raises `IOError`, a
   `StandardError`) — the same guard `Instrumentation.instrument_isolated` (which `instrument_failure` calls) applies to its own warn,
   so a release failure can never mask the migration error or the returned `Result`.

`release_connection` / `lease_connection` are public
`ActiveRecord::ConnectionAdapters::ConnectionPool` API across the supported Rails
7.2–8.1 matrix. `release_connection` releases the current execution context's lease
on that specific pool and no-ops when nothing is leased.

### The capture→lease race

Without the eager lease, there is a window between capturing the pool and the
sticky lease taken in `with_advisory_locks_disabled` where the pool holds zero
leased connections. Under a parallel migrate with a cap, another worker's admission
pass could evict that idle pool; the subsequent `lease_connection` would then
resolve a **different** replacement pool, and the `ensure` would release the stale
captured one — leaking the replacement's lease and recreating the incident for that
pool. The window is narrow and pre-dates this fix, but the eager lease removes it
entirely and makes "everything `migrate_tenant` leases goes through the captured
pool" true rather than nearly-true. Surfaced by an adversarial review panel.

**Untouched by design:**

- `migrate_primary` — uses the app's default pool on the main thread; that pool is
  eviction-protected (`default_tenant_pool?`) and must not be released here.
- End-of-run `evict_migration_pools` — role-scoped bulk teardown; release does not
  replace it.

**Why the release is best-effort:** a release failure must never mask a migration
error or corrupt the returned `Result`. Same rescue+warn posture as
`Tenant.each(release_connection:)`.

## Decisions

### Targeted `release_connection` over handler-wide `:all`

`clear_active_connections!(:all)` (the `Tenant.each` idiom) is tempting for
consistency, but the decider is safety: because the release lives in
`migrate_tenant`, and
`migrate_one` / the sequential path run on a **caller-owned** execution context,
handler-wide `clear_active_connections!(:all)` would release the caller's unrelated
leases (default pool, an outer connection) on those paths.
`Tenant.each(release_connection:)` gets away with `:all` only because the breadth
is gated behind an opt-in flag the caller chooses. Here it would be unconditional.
Targeted per-pool release is safe regardless of caller and makes the
"don't-affect-others" constraint visible in the code.

### No `:all` fallback when `tenant_pool` is nil

`tenant_pool` is captured as the first line inside the `switch` block, before any
lease. It is nil only when we bailed *before* leasing anything (a raising
default-tenant guard or role switch) — so there is nothing of ours to release.
Everything `migrate_tenant` leases goes through the captured pool, so
`tenant_pool&.release_connection` is complete. A `:all` fallback would find nothing
of ours and, on the caller-owned paths, would release the caller's connections —
reintroducing the exact breadth hazard targeted release avoids. A regression test
asserting zero busy connections after each tenant guards a future off-pool lease.

### No per-tenant pool removal

Removing the tenant's migration pool mid-run to shrink the *registered*-pool gauge
would need an identity-checked, admission-coordinated eviction primitive — the
existing `evict_migration_pools` drops **all** migration-role pools and can
disconnect a pool another worker is using. Two hazards make direct per-tenant
removal unsafe: TOCTOU (another context re-acquires the key between release and
remove) and shared-role teardown (dropping `:writing` when no distinct
`migration_role` is configured). Release + existing eviction paths already resolve
the incident.

## Acceptance (corrected)

The card asked for `TenantPoolsLive ~thread-count`. `TenantPoolsLive` is
`PoolObserver#sample!` emitting `PoolManager#stats[:total_pools]` — a count of
**registered** pools, not leased ones. Releasing a connection makes a pool
evictable but does not deregister it, so that gauge stays bounded by the cap
(`max_tenant_pools`), not thread-count. The count that tracks ~thread-count is the
*busy/leased* pool count. Corrected, verifiable acceptance:

- `skip_evict` with `reason: :in_use` → ~0 during a parallel migrate.
- `cap_unmet` → ~0 during the deploy window.
- Busy/leased migration pools ~thread-count (at most one per worker at a time).
- `TenantPoolsLive` (registered pools) bounded by the cap.
- Migration correctness unchanged.

## Testing

`spec/integration/v4/migrator_connection_release_spec.rb`:

- **Success path**: after a run, every tenant pool reports **0 busy connections**
  and **0 open transactions**.
- **Failure path**: `Boom` raises **only for tenants** (not the default), so
  `migrate_primary` succeeds and every tenant genuinely reaches `migrate_tenant`'s
  rescue — asserting `run.failed` covers all tenants, then each pool is released
  with **0 open transactions**. (Raising unconditionally makes `migrate_primary`
  fail first and `run` abort before any tenant migrates, which silently reduces the
  test to a no-op — caught in review.)
- **Skip path**: an up-to-date tenant (`needs_migration?` false) releases cleanly.
- **Caller-connection safety**: leasing pool A then migrating a different tenant B
  leaves A's lease intact and releases B's — fails if the release were `:all`.
- **Sequential cap (admission)**: `max_tenant_pools = 2`, 3 tenants, asserts
  `run.success?` (no vacuous pass), no `cap_unmet`, tenant pools ≤ cap.
- **Parallel cap (admission)**: the production shape — `threads: 2` under the cap;
  asserts `run.success?`, no `cap_unmet`, and no finished pool left leased after
  join. Skipped on SQLite (no concurrent connections); runs on PG/MySQL. This is
  the example that exercises the capture→lease race.

Acceptance-level signal: during a parallel migrate, `skip_evict(:in_use)` and
`cap_unmet` stay ~0; busy pools ~thread-count; `TenantPoolsLive` (registered)
bounded by the cap.

## Scope boundary

- Version bump `4.0.0.alpha9` → `4.0.0.alpha10`, in this PR.
- Adopting apps pick up the fix by bumping their `ros-apartment` dependency; no
  adopter code change is required.
