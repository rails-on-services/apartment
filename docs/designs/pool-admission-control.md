# Pool Admission Control (enforcing max_total_connections at create time)

## TLDR

`max_total_connections` was background GC, not an enforced bound: `PoolManager#fetch_or_create`
always registered a new pool, and the cap was enforced only later by the
`PoolReaper`, which skips in-use/pinned pools. A create-heavy fan-out could exceed
`max_total × pool_size` indefinitely. Fix: **synchronous admission control** — when a
new pool would breach the cap, `fetch_or_create` evicts the LRU *idle* pool inline
before establishing the new one. When no pool can be evicted (all pinned, in use, or
not yet checked out), a `pool_overflow_policy` decides: **`:evict_idle`** (default, soft cap — allow the pool,
emit `:cap_unmet`) or **`:raise`** (`PoolCapacityReached`, hard fail). The reaper keeps
running as the steady-state trimmer.

> **Naming update.** The cap knob is now `max_tenant_pools` (with `max_total_connections`
> deprecated as its alias, removed in v5), and a connection ceiling `max_tenant_connections`
> derives a pool budget on top of it. The bound this document calls `max_total` is
> `Config#effective_pool_budget` = `min(max_tenant_pools, floor(max_tenant_connections /
> tenant_pool_size))`. See [`pool-connection-budget.md`](pool-connection-budget.md). The
> admission mechanism below is unchanged — only the knob names and the derived bound differ.

## Problem

`PoolManager#fetch_or_create` uses `Concurrent::Map#compute_if_absent`: a new tenant
key always creates and registers a pool. Nothing checks `max_total` on that path. The
ceiling lives in `PoolReaper#evict_lru`, which runs on a timer and **skips protected
pools** (pinned by fixtures, or with a leased connection / open transaction).

So with a burst of distinct tenants — or pools held in-use faster than the reaper
evicts — pool count grows past `max_total` and stays there until enough pools go idle.
For a large schema-per-tenant adopter this means total backend connections
(`pool count × tenant_pool_size`) can blow past the budget a PgBouncer / RDS Proxy or
the database itself is sized for. The cap that was supposed to protect that budget does
nothing on the hot path.

## Design

### Admission seam in `fetch_or_create`

When a cap is configured, `PoolManager` routes cold creates through a serialized
admission path:

1. **Hot path unchanged.** An existing pool returns lock-free (a `Concurrent::Map`
   read + timestamp touch). No cap logic on reuse.
2. **Cold path serialized.** Under a per-manager `@create_mutex`, double-check the key,
   then call `admission_controller.admit!(tenant_key)`, then establish + register the
   pool. The capacity check, the eviction, and the insert are atomic with respect to
   other creators, so the count is a true upper bound: only the create path adds pools,
   and it never adds while at capacity (except the documented soft-overflow case).

`admit!` is the `PoolReaper` itself — it already owns eviction policy, the
pinned/in-use protection predicates, and AR-handler deregistration. Reusing it keeps a
single eviction implementation (`evict_tenant`) for both the timer and admission paths.
`PoolManager` stays a cache; the reaper stays the eviction authority; the manager asks
the authority to make room.

```
admit!(incoming):
  return unless max_total
  while pool_count >= max_total:
    break unless evict_one_idle_evictable(exclude: incoming)   # LRU, skip pinned/in-use/default
  return if pool_count < max_total
  apply_overflow_policy(incoming)
```

`admit!` drains to strictly below the cap (so the incoming pool lands at exactly
`max_total`), absorbing any prior soft-overflow at the same time.

### Overflow policy (the no-idle-pool case)

When every other pool is pinned or in-use, eviction can't free a slot. The policy
decides what happens then. Eviction of an idle pool when one *is* available is **not**
policy-dependent — it always happens; the policy only governs saturation.

| Policy | At capacity, an idle pool exists | At capacity, all pinned/in-use |
|---|---|---|
| `:evict_idle` (default) | Evict LRU idle, admit new | **Soft cap** — admit anyway, emit `:cap_unmet` |
| `:raise` | Evict LRU idle, admit new | **Hard fail** — raise `PoolCapacityReached` |

### Recommendation — default `:evict_idle`

**Prioritize request availability; make the hard ceiling opt-in.** `:evict_idle` never
blocks or fails a request: it bounds steady-state growth (every admission evicts before
it adds) and exceeds the cap only when *every* pool reads as busy. This matches the
existing reaper, which already emits `:cap_unmet` rather than killing in-use pools.

> **Correction (measured, 2026-09).** This section originally called the overshoot
> "transient" and "a self-correcting condition the reaper trims as soon as work
> finishes." That holds for **request-shaped** leases, which are returned when the
> executor completes. It is false for a fan-out that switches tenants in a loop without
> releasing between iterations: every visited pool stays leased for the life of the job,
> `protected_pool?` skips all of them, and the overshoot is bounded only by the number of
> tenants the job touches. A Sidekiq process configured `max_tenant_pools: 8` reached 477
> live pools and held them for the job's duration, taking backend connections from a ~340
> baseline to 623-656. The cap was not breached by saturation — with `RAILS_MAX_THREADS: 5`
> at most five of those pools could have been doing work. It was breached by ~472 leaked
> leases.
>
> The policy behaved as specified and `:cap_unmet` fired 1,005 times saying so; the caller
> was wrong. No bound was added, because any ceiling above `max_tenant_pools` is a number
> nobody can derive — adopters who need a hard ceiling have `:raise`, which is what it is
> for. What changed is this rationale, the `in_use`-versus-leak diagnostic in
> `docs/observability.md`, and the scan cost below.

Adopters who must not exceed a backend connection budget under any condition (a fixed
PgBouncer ceiling) opt into `:raise` and shed load at the edge. The cost of `:raise` is
that a saturation spike surfaces as request errors instead of a transient overshoot.

### Request-path latency trade-off

Serializing cold creates under `@create_mutex` means concurrent first-touches of
*different* tenants run one at a time. The whole create block is held under the lock —
not just `establish_connection`, but the pending-migration check and any per-tenant
schema-cache file load that follow it in `ConnectionHandling`. This is deliberate: a hard
count bound requires serializing the check-and-add. It applies only when
`max_total_connections` is set (opt-in), only to cold creates (once per tenant per
worker), never to the hot reuse path. The alternative — a lock-free check — can't bound
the count because two creators can both observe headroom and both add. The widest case is
a deploy cold-start burst, where many workers cold-create concurrently; size
`max_total_connections` and the worker count with that window in mind.

Blast radius of `:raise`: `PoolCapacityReached` propagates out of the create path, so it
surfaces as a 500 in a web request or a failed job — intentional load-shedding, not a
silent drop. `:evict_idle` (default) never fails a request.

### A new pool is protected until its first checkout (#530)

`fetch_or_admit` inserts the new pool and releases `@create_mutex` before the caller leases a connection from it. Until that lease the pool has no connection, so neither `:pinned` nor `:in_use` applied, and an admission on another thread (or the timer's LRU pass) could evict it whenever it was the only candidate left: the state a cap is already struggling in, with every older pool leased. If the eviction finished before the first checkout, the checkout raised `ActiveRecord::ConnectionNotEstablished`, because Rails' `remove_connection_pool` turns off the pool's `automatic_reconnect`. If it landed during the first checkout, the evictor's `disconnect!` waited for it (up to twice `checkout_timeout`, while holding `@create_mutex`, so every cold create in the process waited too), then took the connection back; the caller's next query reconnected it outside any pool the gem or ActiveRecord still tracks, so nothing counted it against the cap and nothing closed it.

The fix is a third protection reason, `:pending`: the pool was inserted less than `PoolReaper::FIRST_CHECKOUT_GRACE` (5 seconds) ago and has no connection yet. Both halves come from state that already exists:

- `PoolManager` records when it inserted each pool (monotonic clock), separately from the last-use timestamp that every `get` refreshes.
- "No connection yet" is `pool.connections.empty?`. ActiveRecord adds a pool's first connection in `adopt_connection` and leases it inside the same `synchronize` block, and `ConnectionPool#connections` reads under that lock, so a pool goes from `:pending` straight to `:in_use` with no moment where it is neither. Verified on Rails 8.1.2.1, 8.1.4.1, and main at da9383d6.

`protection_reason` reads `:pending` before `:in_use`, because each reads `connections` separately and the first connection can arrive between the reads: in the other order, the first read saw no lease and the second saw a connection, so neither guard held. `PoolManager#remove` forgets an insert time only if it belongs to the pool it removed, since the timer path removes without the creation lock and a replacement can record its own insert time in between.

The connect itself is not inside the window. Rails 8.1 adapters connect lazily: `new_connection` builds the adapter object, and the socket opens on first use, after the lease, where `:in_use` already protects the pool. What the grace covers is object construction plus whatever the caller does between resolving the pool and leasing from it, which is microseconds to milliseconds in normal use. The stall described above needs a `new_connection` that blocks; the spec for it stubs one.

**Why the reaper reads the pool instead of a checkout hook clearing a flag.** A hook would have to extend every tenant pool (the `TransactionTaint` extension can't carry it, because `heal_tainted_connections` can turn that off), would run on every checkout for the life of the pool, and would still need the age limit for a pool that is never checked out. Reading `connections` gives the same transition at the cost of one synchronized read per candidate younger than the grace window; older candidates are ruled out by the timestamp alone.

**Why a fixed 5 seconds and no option.** The limit is there for a pool that is resolved and never checked out (a metadata read), which would otherwise stay protected forever. Such a pool holds no connection, so protecting it costs a slot in the pool count, not a backend connection. A creator that takes longer than the limit to reach its first checkout loses the protection, which leaves it where every creator was before this change. Five seconds is far above the normal window and short next to any reaper interval or idle timeout, and a setting with no observable effect in normal use is one nobody can tune.

**Accounting.** Admission tallies a pending candidate in `skipped[:pending]`, so the buckets still sum to `current`; the timer paths emit `skip_evict` with `reason: :pending`.

**Interaction with the overflow policy.** Under `:evict_idle`, a pending candidate the scan has to skip is handled like any busy one: the incoming pool is admitted past the cap and `cap_unmet` fires. The pending pool itself holds no connection, and once its grace has passed it is an ordinary candidate for the next admission or reap; nothing schedules its eviction at the five-second mark. Under `:raise`, an admission whose only evictable candidate is pending raises `PoolCapacityReached` instead of evicting a pool another thread is about to use: the trade `:raise` already makes for busy pools, applied to one more kind of busy.

**What it does not close.** The check-then-act race on `PoolManager#remove` (a pool leased between the in-use check and the removal) is unchanged. This closes only the window the manager can see, between its own insert and the first lease.

## Alternatives considered

- **Enforce in the reaper only (status quo).** Eventually-consistent; cannot bound a
  burst. This is the bug.
- **Admission in `ConnectionHandling` before `fetch_or_create`.** The size-check and the
  create aren't atomic across request threads, so the count can overshoot by the number
  of concurrent cold creates. Rejected for a non-atomic bound.
- **`:block` policy (wait for a pool to free, then evict).** Considered and **deferred.**
  It needs a wait-timeout config and condition-variable signaling, holds `@create_mutex`
  while parked (stalling all other cold creates), and buys little over the two shipped
  policies: `:evict_idle` already prevents unbounded growth, and `:raise` already gives a
  hard ceiling with simpler, more predictable failure semantics than a bounded wait that
  ends in a raise anyway. No adopter has asked for blocking back-pressure. Adding it later
  is localized: a third `when` in `apply_overflow_policy` plus a timeout config. Revisit
  if an adopter needs to throttle (not fail) at saturation.
- **Evict a single pool per admission (no drain loop).** Keeps net growth flat but never
  recovers from a prior overshoot inline. The drain loop converges without waiting for the
  reaper, at negligible cost (pool count is small).

## Configuration

- `pool_overflow_policy` — `:evict_idle` (default) or `:raise`. Only meaningful with
  a pool budget set (`max_tenant_pools` / `max_tenant_connections`).

## Scope / out of scope

- In scope: synchronous admission, the two policies, reuse of the reaper's eviction.
- Out of scope: `:block` (deferred, above); the libpq `options` search_path change
  (issue #438); per-tenant pool sizing (issue A, shipped separately).

## Known limitations & shared races

- **`:evict_idle` is a soft cap with no upper bound.** It bounds steady-state growth
  (every admission evicts before it adds) but, when *every* pool is pinned or in use, it
  admits the new pool and emits `:cap_unmet` rather than blocking or failing. Nothing
  caps how far past `max_total` that can go: under a non-releasing fan-out it reached
  **60x the configured cap** in production (see the correction above). Adopters who need
  a hard ceiling (a fixed PgBouncer / RDS Proxy budget) must set
  `pool_overflow_policy: :raise`. Adopters staying on `:evict_idle` should iterate with
  `Apartment::Tenant.each(tenants, release_connection: true)` rather than a bare
  `switch` loop, and should alarm on `cap_unmet`.
- **The admission scan is O(n) per cold create, so O(n²) across a create-heavy fan-out.**
  Finding the LRU evictable pool means walking every pool, and there is no cheap signal
  that would let a later admission skip a scan an earlier one already failed. The
  instrumentation amplifier was removed (per-candidate `:skip_evict` on this path became
  one `skipped:` tally on `:cap_unmet`, and the count now comes from `PoolManager#total_pools`
  rather than `#stats`, which materialized the whole key array), which is what made the
  measured breach expensive rather than merely visible. The residual walk stays.
- **Eviction is best-effort (TOCTOU).** `admit!` reuses the reaper's `protected_pool?`
  → `evict_tenant` sequence, which checks pinned/in-use then removes as separate steps.
  A pool can become in-use in the sub-millisecond window between. This is the same
  race the background reaper already has (see `docs/testing.md`, "Pool lifecycle in
  tests") — admission adds a request-thread trigger but no new race class. Cost of an
  unlucky race is an in-flight query error on that pool, not cross-tenant data loss
  (pool config is tenant-specific; disconnect fails closed). The longer window between a
  pool's insert and its creator's first checkout is closed by `:pending` (above); this
  bullet is about pools that already had a connection.
- **Do not resolve tenant pools from eviction hooks or admission-time subscribers.**
  `@create_mutex` is non-reentrant; a custom `on_evict` callback or `:evict`/`:cap_unmet`
  subscriber that calls `ActiveRecord::Base.connection_pool` for an uncached tenant on
  the creating thread would self-deadlock. The shipped paths don't do this.
- **Cap accounting trusts `PoolManager`'s count.** A pool that AR registers but
  `PoolManager` never stores (a post-`establish_connection` failure in
  `ConnectionHandling`) would undercount toward the cap. `ConnectionHandling`
  deregisters the shard on such failures so the count stays honest.

## Testing

- `admit!` at capacity evicts the LRU idle pool; below capacity and unconfigured-cap are
  no-ops.
- All-in-use saturation: `:evict_idle` allows overflow + emits `:cap_unmet`; `:raise`
  raises `PoolCapacityReached`.
- `fetch_or_create` calls `admit!` on cold create only (not on warm reuse); the count
  stays `<= max_total` across a create fan-out with idle pools, without running the
  reaper.
- No regression to the reaper timer path (idle + LRU eviction specs unchanged).
- A pool with no connection, built within `FIRST_CHECKOUT_GRACE`, is skipped and tallied as `pending` by admission and reported as `skip_evict` `reason: :pending` by the timer; past the grace, or once it has an idle connection, it is evicted as before; `:raise` raises rather than evict it.
- With real ActiveRecord pools (`spec/integration/v4/pool_admission_spec.rb`): a pool resolved and not yet checked out survives an admission and serves its first query, and an admission that lands while the first checkout is blocked inside a stubbed `new_connection` leaves the pool tracked and holding that connection.
