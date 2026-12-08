# Fixture Pool Lifecycle

Status: living. Last consolidated 2026-05-19 after PRs #399, #400, #403 (which squashed the `reset_tenant_pools!` guard, the integration spec, and the docs invariant section onto `main` as `abcf755`), and #404 (the escape-hatch docs pass).

> **Numbering note.** Two independent number spaces appear below. *Failure-class members* (the table under "Failure class members") are numbered 1–10. *Workstream items* are numbered within their bucket — Shipped #1–7, Eventually #7 (the residual of the same item that Shipped #7 closed in part), Never #1–7. References always name the space: "failure-class member 4" vs "Shipped #6" / "Never #6". A bare "#N" inside a bucket refers to that bucket.

## TLDR

Pool-lifecycle APIs invoked while Rails owns a fixture transaction can produce silent test pollution. Members 1–4 of the failure class are closed: the reaper guards (#399 pinned, #400 in-use), the `reset_tenant_pools!` guard (`abcf755`), and the (a′) lazy-enrollment probe — the integration spec is green on Rails 7.2 / 8.0 / 8.1 + PG, re-verified 2026-05-19. The contingent `preload_test_pools!` helper retires as YAGNI on the same evidence. The escape-hatch piece (originally "`Apartment::Test::Truncation`") closes as docs-only: a three-CLI panel + guard-scope verification settled that `use_transactional_tests = false` is the Rails-native opt-out, and the existing guard already scopes to tenant pools. The recipe lives in [`docs/testing.md` § Cycling pools mid-suite](../testing.md#cycling-pools-mid-suite).

## The invariant

Pool lifecycle changes during fixture-transaction ownership are a violation.

In code form: when Rails' transactional fixtures own one or more pools (detected via the `@pinned_connection` ivar that `ConnectionPool#pin_connection!` sets), no Apartment API should discard or replace those pools. Tests that need to cycle pools opt out of fixture transactions explicitly.

This is the broader rule the in-use guard from #400 specialized for the reaper case. Generalizing it to other lifecycle APIs is the work in scope here.

## Failure class members

| # | Member | Status | Mechanism |
|---|---|---|---|
| 1 | Reaper evicts pinned pool | Closed (#399) | `PoolReaper` removed the pool that fixtures had pinned for rollback. |
| 2 | Reaper evicts pool with in-flight tx | Closed (#400) | `PoolReaper` removed a pool with leased connections or open transactions. |
| 3 | `reset_tenant_pools!` mid-suite | Closed (`abcf755`) | Cleanup hook discards tenant pools; next example's `setup_fixtures` snapshots `connection_pool_list` without them; lazy-recreated pools have new object identity and don't enroll in the fixture tx. Guard raises `Apartment::FixtureLifecycleViolation` in test env. |
| 4 | Lazy create after `setup_fixtures` (no reset) | Closed (`abcf755`; re-verified 2026-05-19) | First `switch(:foo)` in example body materializes a pool post-snapshot. Integration spec's (a′) tiebreaker asserts rollback (not just visibility) of rows written via lazy pools; green on Rails 7.2 / 8.0 / 8.1 + PG. Lazy enrollment is reliable. |
| 5 | Non-`:writing` roles / replicas (lifecycle) | Role axis closed; multi-DB axis open | AR snapshots only `connection_pool_list(:writing)` at fixture setup, so a `:reading` tenant pool enrolls solely via the lazy `!connection.active_record` subscriber. `fixture_pool_lifecycle_spec.rb`'s `:reading` context + both-roles example prove that pool pins, trips the guard, and rebuilds with fresh identity per handler (distinct, independently-pinned objects). Same-physical-DB second role; the multi-physical-DB axis (a `:reading` role on a separate database via `connects_to`) is the open residual. See `docs/designs/reading-role-test-support.md`. |
| 6 | Parallel-example concurrency | Out of scope here | Order-dependent flakes and concurrent flakes are different families; this doc tracks the order-dependent class only. |
| 7 | `PQTRANS_INERROR` taint | **Closed** — checkin heal shipped | A statement Rails did not wrap fails while a transaction Rails will not unwind stays open. Reachable in **production**, not only under fixtures: AR's `active?` probes with an empty query (which does not error in an aborted transaction), so `verify!` calls a poisoned connection healthy and the pool serves it to the next caller — and under pool-per-tenant that is the tenant's *only* connection. Healed at pool checkin via `conn.reset!`; fixture-pinned connections are skipped, because their transaction belongs to `teardown_fixtures`. PostgreSQL-only. Design: [`transaction-taint-detection.md`](transaction-taint-detection.md). |
| 8 | Schema cache / prepared-statement drift after tenant DDL | Reactive recovery shipped | v4's pool-per-tenant gives each tenant its own schema cache (no cross-tenant drift) and AR self-heals PG prepared statements; the residual shared/pinned-table-DDL amplifier is handled by the manual `Apartment::Tenant.reload_schema_cache!` recovery helper (current-process). Cross-process proactive invalidation stays deferred (transport seam). See `docs/designs/v4-schema-cache-recovery.md`. |
| 9 | Within-process thread / job boundaries | Suspected | Sidekiq inline, async executors, parallel_tests workers, or app-level threads that `switch` a tenant inside a worker thread may resolve pools differently from the originating thread. Different family from #6 (RSpec parallel examples). |
| 10 | Cross-role read visibility under fixtures | Suspected (verified gap) | Under transactional fixtures a tenant's `:reading` pool is a distinct connection from its `:writing` pool and is never connection-shared (AR's `setup_shared_connection_pool` collapses only same-shard pools; apartment's tenant pools live on per-`tenant:role` shards). So a read through `:reading` does not see the `:writing` pool's uncommitted in-test writes (probe: 3 rows written under `:writing`, count under `:reading` = 0), and Rails forbids writing through `:reading` outright. In a real primary/replica app on transactional tests, reads-see-writes is expected (the purpose of `setup_shared_connection_pool`); apartment does not arrange it for tenant pools. Surfaced 2026-06 while building the member-5 `:reading` coverage; tracked, not fixed. |

Failure-class members 1–4 are closed; the workstream's escape-hatch question (originally tracked as workstream item 6) is closed docs-only — see Shipped #6. Member 5's role axis (lifecycle per handler) is now closed via a same-database `:reading` role in the integration helper (see Shipped #7 below and `docs/designs/reading-role-test-support.md`); its multi-physical-DB axis stays open, and the work surfaced member 10 (cross-role read visibility under fixtures). **Member 7 is closed** ([`transaction-taint-detection.md`](transaction-taint-detection.md)) — and note it turned out **not** to be a fixture-only member at all, which is why it now carries its own design doc. Failure-class members 8, 9, 10 are tracked but not in scope this iteration.

## Shipped

Failure-class members 1–4 and the workstream's escape-hatch resolution. Detail kept here so future contributors can find the work without git archaeology.

1. **Reaper pinned-pool guard** (#399). `PoolReaper` skips pools where `pool_pinned?` returns true. Detection lives in `lib/apartment/pool_reaper.rb:164-168`.

2. **Reaper in-use guard** (#400). `PoolReaper` skips pools with leased connections or open transactions via `pool_in_use?` at `lib/apartment/pool_reaper.rb:175-182`.

3. **`reset_tenant_pools!` guard** (`abcf755`, via PR #403's squash; PR #402 was closed as merged-via-#403 after a branching mistake). Refuses the call when any pool carries `@pinned_connection`, raising `Apartment::FixtureLifecycleViolation` (defined in `lib/apartment/errors.rb`). Test-env-scoped via `Rails.env.test?`; production keeps existing semantics. Reuses the same `@pinned_connection` detection primitive — no new heuristics.

   Contract-locked error text (asserted by the integration spec):

   ```
   Apartment::FixtureLifecycleViolation: reset_tenant_pools! called while pool
   'acme:writing' is pinned (by Rails' transactional fixtures, or by a test cleaner
   that pins connections with pin_connection!). Discarding a pinned pool breaks the
   test's rollback, so call reset_tenant_pools! after the pin is released: after
   the cleaner's clean step, or outside transactional fixtures
   (use_transactional_tests = false, cleaning up by deletion). A pin left by an
   earlier example whose cleaner never ran its clean step is never released; fix
   that example instead. See docs/testing.md, "Pool lifecycle in tests".
   ```

   The message previously pointed at an `Apartment::Test::Truncation` module on the roadmap. The escape-hatch workstream item (Shipped #6) is now closed docs-only — see [docs/testing.md § Cycling pools mid-suite](../testing.md#cycling-pools-mid-suite) for the recipe. The message text was updated in lockstep so the violation directs users to the actual documented opt-out. It changed again once docs/testing.md documented a DatabaseCleaner strategy that pins every writing pool (#515): the guard reads `@pinned_connection`, not who set it, so a suite with transactional fixtures already off was told to turn them off. The message now names both owners of a pin, says to reset after the pin is released, and names the case where nothing will release it: a pin an earlier example took and never released.

4. **Integration spec** (`spec/integration/v4/fixture_pool_lifecycle_spec.rb`, `abcf755`). At closure, five `:writing` examples covered the guard, the contract-locked message, the negative case, the pool-identity mechanism, and the (a′) tiebreaker. Re-verified 2026-05-19: green on Rails 7.2 / 8.0 / 8.1 + PG, all matrix versions. The (a′) result confirms lazy enrollment is reliable, so `preload_test_pools!` stays unbuilt (see Never #6). (The spec has since grown a `:reading` context + a both-roles example — see Shipped #7.)

5. **`docs/testing.md` invariant section** (`abcf755`). Opens with the v3→v4 posture (v3's pain was a variable problem — which `search_path` is current; v4's pain is a resource lifecycle problem — does the pool still exist with the object identity fixtures enrolled), then states the rule and points back here.

6. **Escape hatch for specs that cycle pools** (closed 2026-05-19, docs-only). The originally-scoped item was "ship `Apartment::Test::Truncation` / `Apartment::Test::CrossTenant` as code." A three-CLI panel (codex / gemini / cursor) converged on Rails' `self.use_transactional_tests = false` as the supported opt-out across the 7.2 / 8.0 / 8.1 matrix; an inspection of `Apartment.guard_pinned_pools_during_fixtures!` confirmed the guard iterates `@pool_manager.each_pair` only — primary is never checked, so the surgical "guard scopes to tenant pools" path is already in place by construction. The hatch is therefore the opt-out itself; cleanup is a documented recipe (`DatabaseCleaner.strategy = :deletion` + `clean_pinned_models!` + `reset_tenant_pools!` last). Recipe: [`docs/testing.md` § Cycling pools mid-suite](../testing.md#cycling-pools-mid-suite). Rejection of the code-shipping shapes recorded in Never #7.

7. **Multi-handler / `:reading` lifecycle coverage** (role axis of member 5). `register_reading_role!` in the integration helper registers a same-database `:reading` default pool; `fixture_pool_lifecycle_spec.rb` gains a `:reading` context (read-based — Rails forbids writes through `:reading`) and a both-roles example proving a per-tenant `:reading` pool pins, trips the guard, and rebuilds with fresh identity per handler, coexisting with the `:writing` pool as a distinct, independently-pinned object. The earlier "deferred until the dummy app gains read replicas" framing named the wrong surface: the spec runs over the programmatic `V4IntegrationHelper`, not the dummy app, and the role axis needs no replication. Design: `docs/designs/reading-role-test-support.md`. Residual axes (multi-physical-DB, cross-role read visibility) stay in Eventually #7 / member 10.

Downstream cleanup that becomes delete-candidates with these guards in place: the `reset_tenant_pools!` call in cross-tenant test cleanup, the companion best-effort `ROLLBACK` loop guarding `PQTRANS_INERROR` taint (**delete this one on its own merits — it is actively harmful; see member 7**), and manual eager-load stubs added to work around the resulting query pollution. Consumer removals are on their own timeline. Kept-on-purpose: around-hook helpers like `with_tenants` that define a tenant set without cycling pools mid-test — these are ergonomics, not workarounds.

## Eventually (>1mo, deferred)

7. **Residual `:reading` axes** (member 5 role axis is shipped — see Shipped #7). Two pieces remain deferred: (a) the **multi-physical-DB axis** — a `:reading` role whose `pool_config` carries a different `database` key (`connects_to database: { writing:, reading: }`), cheaply approximated by a second database name on the same server; and (b) **cross-role read visibility** under fixtures (member 10) — making a tenant `:reading` pool see the `:writing` pool's in-test writes, which apartment does not currently arrange. Neither is needed for the lifecycle invariant; both await adopter-reported need.

## Never

These are explicit rejections, with the reason recorded so they don't get re-litigated.

1. **Re-enroll lazy pools at switch time** (the original (a) shape). Hooking AR's `TestFixtures` rollback path symmetrically to enroll pools created mid-test fights AR internals that aren't designed for dynamic mid-transaction pool registration. Race-prone, version-fragile, and made redundant by the (a′) tiebreaker outcome — lazy enrollment already works.

2. **Bypass fixture transactions on the gem's side without explicit user opt-in**. Test isolation strategy belongs to the consumer; the gem refuses to silently change it. The documented opt-out (workstream item 6) is Rails' `self.use_transactional_tests = false` — explicit, at the consumer's site, in a primitive they already know.

3. **Patch `connection_pool_list` to dynamically include lazy pools**. AR's snapshot semantics are deliberate; subverting them at the consumer's expense breaks isolation contracts elsewhere (savepoint enrollment, role resolution, role-specific pool lookup). The (a′) result shows the patch is also unnecessary — lazy pools enroll on first use.

4. **Test-mode `SET search_path` switching** (rejected previously in `v4-test-fixtures-compatibility.md`). Re-introduces the runtime search_path mutation v4 eliminated; undermines pool-per-tenant as the production code path.

5. **Auto-invoke `preload_test_pools!` from the railtie**. Was the safety valve for the rejected helper below. If the helper ever returns, opt-in remains the contract — `tenants_provider` may DB-query at boot or reference tenants that don't yet exist.

6. **`Apartment::Tenant.preload_test_pools!`** (retired 2026-05-19). The original contingent fix: walk `tenants_provider` and materialize pools before the first `setup_fixtures` so they would enroll in the fixture transaction. The (a′) tiebreaker in `spec/integration/v4/fixture_pool_lifecycle_spec.rb` proved lazy enrollment is reliable — rows written via a pool first materialized inside an example roll back at teardown on all matrix versions (Rails 7.2 / 8.0 / 8.1 + PG, re-verified 2026-05-19). The helper would be code shipped for a failure mode that doesn't occur. If multi-handler / `:reading` variants (workstream item 7) surface a divergence, revisit on fresh evidence.

7. **Shipping a code module for the escape hatch** (rejected 2026-05-19). The original design listed two candidate shapes: an RSpec metadata flag flipping `use_transactional_fixtures` per-example, and an `include Apartment::Test::CrossTenant` (or `Truncation`) helper. Rejected on three grounds. (a) Per-example flipping fights Rails internals — `config.use_transactional_fixtures` is global; community recipes that flip it mid-suite are version-fragile (referenced explicitly as a constraint in the panel brief). (b) An include helper would wrap Rails' supported `self.use_transactional_tests = false` primitive plus a `DatabaseCleaner` recipe — the wrapping adds API surface for downstream consumers, version-coupling, and a third place for the cleanup contract to drift from docs. (c) The three-CLI panel (codex / gemini / cursor) distributed weight across "include helper" and "docs-only"; cursor explicitly allocated 0.20 to docs-only, and the post-panel guard-scope verification eliminated the architectural concern that motivated owning the contract in code. Net: the recipe is documented in [`docs/testing.md` § Cycling pools mid-suite](../testing.md#cycling-pools-mid-suite); the gem ships no `Apartment::Test::*` module.

## Wishlist (>1 month, deferred)

Items the broader-class observation surfaced but that need their own design conversations before they enter a roadmap.

- **Parallel-spec safety hardening**. Order-dependent flakes (this doc) and concurrent flakes are different families. Process-scoping the `reset_tenant_pools!` guard is one piece; broader concurrent-fixture-tx semantics is its own investigation.
- **`PQTRANS_INERROR` taint** (failure-class member 7) — ✅ **SHIPPED. Design: [`transaction-taint-detection.md`](transaction-taint-detection.md).**

  **Two claims in the 2026-07-12 draft of this bullet were wrong, and the corrections are the design.** It recorded the failure as **test-only**, reasoning from the fact that the adopter's `ROLLBACK` loop appears only in their test cleanup. That inference does not hold: their *workaround* is test-only, but the *failure* is not. A poisoned connection passes ActiveRecord's health check (`active?` probes with an empty query, which does not error in an aborted transaction) and is served to the next caller, so under pool-per-tenant a tenant can be dead on a worker until the process restarts. It also scoped the fix as **a recovery path in `Tenant.switch`'s ensure block**, which is the wrong seam: `switch` cannot observe the production failure, misses `switch!` / `reset` / `each`, and would couple a SQL-free context swap to pool internals.

  Shipped instead as a **detect-and-heal at pool checkin** on Apartment-owned tenant pools, PostgreSQL-only, with fixture-pinned connections skipped by construction (they never reach `checkin`). The adopter's savepoint regression is explained and recorded: a raw `ROLLBACK` silently destroys the *enclosing* transaction, which is why it must never ship and why their loop is a delete-candidate rather than a pattern to adopt.
- **Schema cache invalidation on tenant DDL** (failure-class member 8). Pinned-model joins after one tenant's DDL may resolve against stale caches. Needs adapter-specific design (PG vs MySQL diverge on cache invalidation primitives).
- **Adapter-specific savepoint behavior**. PG schema adapter under `pin_connection!` with DDL inside a tenant tx may detach the savepoint stack. Sanity check is in the existing integration spec; deeper coverage is wishlist.
- **Within-process thread / job boundaries** (failure-class member 9) — ✅ **CLOSED (2026-07-13): audited clean, then refuted.** Design: [`out-of-band-tenant-ddl.md`](out-of-band-tenant-ddl.md).

  The **threading** hazard was audited clean (2026-07-12): the adopter runs **none** of the risky patterns — Sidekiq is faked in specs (the two inline opt-ins run synchronously on the example's own thread), CI shards across **OS processes** rather than `parallel_tests` threads, and there are **zero** occurrences of `Tenant.switch`/`switch!` inside `Thread.new`, `Concurrent::Future`, or similar. Their only async executor never touches ActiveRecord. Nothing has bitten — from a codebase that would have surfaced it.

  The **out-of-band DDL** hazard it was rescoped to was then **refuted by live-database probes**: a warm pool survives an external drop-and-recreate on every engine (`search_path` is a name re-resolved per query, not a baked handle; a killed backend self-heals on AR's next checkout). No eviction helper ships. The probes did expose a real, DDL-unrelated defect — `deregister_shard` and `remove_tenant` were each half of one operation, and either alone was wrong — which is fixed.

  What the audit *did* surface is an **API gap, not a bug — and it is about out-of-band DDL, not threads.** The one pool-aware call site is a restore path: an external tool (a shell `pg_restore`) drops and recreates a tenant's schema outside ActiveRecord entirely. The tenant's warm v4 pool still holds a connection with a baked `search_path` and a schema cache of now-dead table OIDs, so the next `switch` raises `PG::UndefinedTable`. It hand-rolls a two-step eviction — `Apartment.pool_manager.remove_tenant(tenant)`, then `Apartment.deregister_shard(key)` per removed pool — to recover.

  That two-step is the leaky seam, and the gem already contains its twin: `Apartment::Migrator#evict_migration_pools` (`lib/apartment/migrator.rb:221`) does the same `remove` + `deregister_shard` pair, scoped by **role**. W3 is largely promoting it to public API scoped by **tenant** — and drawing an explicit line against the shipped `Tenant.reload_schema_cache!` (member 8), which clears caches but cannot fix a baked `search_path` or a recreated schema. Shape the contract around **out-of-band tenant DDL**, not the threading hazard we hypothesized.

## Detection primitives

Where the invariant lives in code:

- `ConnectionPool#pin_connection!` (Rails 7.1+) sets `@pinned_connection`. Apartment reads this ivar in `lib/apartment/pool_reaper.rb:164-168` via `pool_pinned?`. The `reset_tenant_pools!` guard (#2) reuses the same primitive; no new heuristics.
- `ConnectionPool#in_use?` and `Connection#open_transactions` (public API). Reaper already uses these for the in-use guard (`pool_in_use?` at `lib/apartment/pool_reaper.rb:175-182`). Available for any future lifecycle guard.
- `ActiveRecord::Base.connection_handler.connection_pool_list(:writing)` — the pools `setup_transactional_fixtures` snapshots and pins *eagerly* (verified against ActiveRecord 8.0/8.1 `test_fixtures.rb`). `:reading` and any lazily-created pools are NOT in this snapshot; they enroll only through the `!connection.active_record` subscriber, which pins by the current role. This `:writing`-eager / `:reading`-lazy asymmetry is the per-handler risk member 5 names. Read-only from Apartment's side; do not mutate.

Across Rails 7.2 / 8.0 / 8.1 the `@pinned_connection` semantics are stable. 8.x+ may rename or refactor; the integration spec covers all matrix versions, and any divergence surfaces there.

## Cross-references

- `docs/designs/v4-test-fixtures-compatibility.md` — the `setup_shared_connection_pool` patch (PRs #379, #380). This doc generalizes that work to other lifecycle APIs.
- `docs/testing.md` — consumer-facing summary of the invariant and the available test helpers.
- `lib/apartment/pool_reaper.rb` — existing pinned and in-use guards (PRs #399, #400); the `reset_tenant_pools!` guard reuses the same primitives.
- `lib/apartment/errors.rb` — `FixtureLifecycleViolation` definition.
- `spec/integration/v4/fixture_pool_lifecycle_spec.rb` — the integration coverage that closes failure-class members 3 and 4.
- `Apartment::Tenant.with_tenants_provider` / `with_tenants` (PRs #391, #395) — block-scoped tenant-resolver overrides that consumers use to define a tenant set for a test suite without cycling pools. Adjacent but independent of this failure class; named here so future contributors don't conflate them with the docs-only escape-hatch recipe (workstream item 6).

## Origin

PR #400 closed the reaper variant of the failure class. A downstream consumer bumped to `a89aa0b` and reported a remaining order-dependent flake, bisected to a `reset_tenant_pools!` call in a `cross_tenant` shared context. Three-CLI consultation (cursor, codex, gemini) converged on the lifecycle-invariant framing and on the (a′) lazy-enrollment question as evidence-gated. The integration spec landed the evidence: (a′) is green across the matrix, so the contingent `preload_test_pools!` helper retires unbuilt.
