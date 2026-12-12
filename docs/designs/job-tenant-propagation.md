# Job tenant propagation: Active Job in core, a generator for Sidekiq

Status: draft. Living doc, updated in place as the feature lands. Replaces the "Job Middleware" plan in [apartment-v4.md](apartment-v4.md#job-middleware), whose premise was wrong.

## Summary

- **Active Job handling moves into core, opt-in.** `config.active_job_tenant_propagation = true` makes every Active Job job (the app's own, `deliver_later` mail, Active Storage's jobs) run in the tenant it was created in, on every backend: Solid Queue, GoodJob, Sidekiq's Active Job adapter, and the test, inline, and async adapters. It is a port of `ros-apartment-activejob` 1.1.0 with that release's two known limitations fixed. See [Active Job extension](#active-job-extension).
- **Native Sidekiq jobs get a generator, not core code.** `rails generate apartment:sidekiq` writes a client and server middleware pair into the app, which owns and edits it from then on. Core never loads Sidekiq. See [Sidekiq generator](#sidekiq-generator).
- **Both companion gems are deprecated for 4.x**, once a stable 4.0 ships these replacements. On 3.x they stay the supported path and keep getting fixes; nothing is yanked. See [Companion deprecation](#companion-deprecation).
- **Nothing changes for an app that does not opt in.** Apps that pass the tenant as a job argument and switch inside `perform` keep working as they do on v3 without a companion.
- **Queued jobs survive the upgrade.** The extension reads `ros-apartment-activejob`'s `"tenant"` key and the generated middleware reads `ros-apartment-sidekiq`'s `"apartment"` key, so jobs enqueued before the switch keep their tenant.
- **Verified safe:** the extension's behaviour is the 1.1.0 module's, which was reproduced and probed against Rails 8.1.4.1 with ros-apartment 4.0.0.alpha15 (test adapter with and without a block, inline `perform_now`, GlobalID arguments, deferred enqueue, `retry_on`).

## Contents

- [Why](#why)
- [Goals, non-goals, and anti-goals](#goals-non-goals-and-anti-goals)
- [Approaches considered](#approaches-considered)
- [Active Job extension](#active-job-extension)
- [Settings and boot checks](#settings-and-boot-checks)
- [Sidekiq generator](#sidekiq-generator)
- [Companion deprecation](#companion-deprecation)
- [Docs to change](#docs-to-change)
- [Testing](#testing)
- [Risks and follow-ups](#risks-and-follow-ups)
- [Decided here, and left to the builder](#decided-here-and-left-to-the-builder)

## Why

**v4 keeps the tenant in `Apartment::Current`, and nothing carries it into a job.** v3 kept it on the database connection; v4 keeps it in `ActiveSupport::CurrentAttributes`, which lives only as long as the request, job, or block that set it.

**The v4 design assumed the job backends would carry it. They do not.**

- **Sidekiq** carries a `CurrentAttributes` class only after `Sidekiq::CurrentAttributes.persist("Klass")`, and restores it by plain assignment (`klass.set(attrs)`). That skips `Tenant.switch`: no `:switch` callbacks, no `tenant=` log tag, no strict-mode guard. Persisting `Apartment::Current` would also carry `migrating` and `tenant_override` into every job.
- **Solid Queue** relies on Active Job for serialization and has no `CurrentAttributes` code.
- **Active Job** carries nothing. A typed job-attributes API ([rails/rails#57208](https://github.com/rails/rails/pull/57208)) is on Rails main only, not in 8.1.

**Rails 8.1 clears `CurrentAttributes` around a job run outside an executor.** `ActiveJob::Base.execute` wraps the job in the app's reloader; when no executor is active (the inline, async, and test adapters, a rake task), that wrap starts a fresh one, and its completion resets every `CurrentAttributes` class. A tenant set around `execute` never reaches `perform`. This is why `ros-apartment-activejob` 1.0.1 ran jobs with no tenant on v4 ([apartment-activejob#4](https://github.com/rails-on-services/apartment-activejob/issues/4)).

**The obvious hand-written fixes are wrong.**

- **An `around_perform` that switches** is too late: Active Job loads GlobalID arguments in `perform_now` before it runs the perform callbacks, so records load from the wrong tenant. A probe against Rails 8.1.4.1 showed `{tenant: "acme", widget: "default widget"}`.
- **Passing the tenant and switching inside `perform`**, which [upgrading-to-v4.md](../upgrading-to-v4.md) recommends today, has the same flaw for record arguments, and cannot reach jobs the app did not write (`deliver_later` mail, Active Storage's analyze and purge jobs).
- **Reading the tenant at enqueue time** misses jobs Rails enqueues later: with `enqueue_after_transaction_commit` and `perform_all_later`, the push happens at commit, after the caller may have left the tenant.

**Native Sidekiq is the easy case.** A native `Sidekiq::Job` has no argument deserialization step, and Sidekiq runs server middleware inside its Rails executor wrap, so a middleware switch reaches `perform`. `ros-apartment-sidekiq` is a ten-line client and server pair. Anyone can own that code, so core should not.

## Goals, non-goals, and anti-goals

**Goals**

- **An app that opts in** gets every Active Job job running in the tenant that was current when the job was created, on every Active Job backend, including retries and record arguments.
- **A native Sidekiq app** gets the same with one generator command, and owns the code it gets.
- **An app that does not opt in** sees no change.
- **Jobs already queued** by either companion keep their tenant after the upgrade.

**Non-goals**

- **v3 support.** The companions remain the v3 path.
- **A typed error for a job whose tenant was deleted.** Today such a job fails loudly with the adapter's error; a typed error is a follow-up ([Risks and follow-ups](#risks-and-follow-ups)).
- **Carrying other `Apartment::Current` attributes** (`migrating`, `tenant_override`, `previous_tenant`).
- **Backend-specific hooks** for Solid Queue or GoodJob; the Active Job extension covers them.

**Anti-goals** (this failed even if it technically works)

- **Two mechanisms switching the same job.** Exactly one owner per job, always.
- **Strict mode raising for a job created outside a tenant.** `default_tenant_switch_allowed = false` must not break jobs that never had a tenant.
- **Core loading Sidekiq** or depending on its versions.

## Approaches considered

| Approach | Outcome |
|---|---|
| Active Job in core, opt-in; Sidekiq via generator | **Picked** |
| Active Job and Sidekiq middleware both in core | Rejected: core takes Sidekiq's versions for ten lines |
| Active Job in core on by default | Rejected: changes jobs of apps that never asked |
| `Sidekiq::CurrentAttributes.persist(Apartment::Current)` | Rejected: bypasses `Tenant.switch` |
| Keep the companions, or merge them into one jobs gem | Rejected: Active Job correctness depends on core internals |
| Docs recipes only, no core code | Rejected for Active Job: the hard cases above |
| `around_perform` switch (the v4 design's plan) | Rejected: GlobalID arguments load first |

**Why Active Job belongs in core.** The extension's correctness depends on core internals: `Apartment::Current`, how the executor resets it, the strict-mode guard, and `Tenant.switch`'s semantics. 1.1.0 needed three review rounds because a separately versioned gem had to track those across v3 and v4. Both other maintained Rails tenancy gems ship it in core: acts_as_tenant prepends its extension via `ActiveSupport.on_load(:active_job)`, and activerecord-tenanted prepends its `Job` module from its Railtie.

**Why opt-in.** Most apps run some Active Job jobs even without defining one (mail and Active Storage), and an app that already passes the tenant itself has nothing to gain from a change it did not ask for. The apps that lose something under opt-in are the companion's users, and a [boot warning](#settings-and-boot-checks) names the setting that replaces the gem.

**Why a generator for Sidekiq.** The middleware is small, apps tailor it (some skip propagation for global jobs, some add error-tracker context), and a generated file keeps core free of Sidekiq. The cost is that a later fix does not reach a file an app already generated; at this size that is accepted. acts_as_tenant also keeps Sidekiq out of its automatic wiring (its middleware is a file the app requires and registers).

## Active Job extension

**`Apartment::Jobs::ActiveJobExtension`**, in `lib/apartment/jobs/active_job_extension.rb`, prepended to `ActiveJob::Base` when the setting is on. The constant differs from the companion's `Apartment::ActiveJob` so both can be loaded during a migration and the boot check can tell them apart.

**Capture in `initialize`, from `Apartment::Current.tenant`.** Reading the raw attribute rather than `Tenant.current` keeps "no tenant entered" (nil) apart from "the default tenant", which is what lets strict mode work (below). Capturing at creation rather than at `serialize` covers deferred enqueues.

**`serialize` writes `"tenant"`; `deserialize` reads it.** The key is the companion's, so payloads it wrote still load. A payload with no key, or a nil value, means no tenant was entered. A companion payload carries the resolved default tenant's name instead of nil for such jobs, which the default rule below handles.

**`perform_now` switches, after Rails has started the executor and before it loads arguments.** For a captured value `t`:

- **nil:** call `super` unchanged. The job runs in whatever context is ambient: none under a backend (a fresh executor), the caller's for an inline `perform_now`.
- **The default tenant:** `Apartment::Tenant.with_default_tenant { super }`, which strict mode exempts.
- **Already current** (`Apartment::Current.tenant.to_s == t.to_s`): call `super` unchanged, so a job that arrives in its tenant is not switched twice.
- **Otherwise:** `Apartment::Tenant.switch(t) { super }`.

**The class-level `execute` restores the caller's state; it does not switch.** Its only job is the inline case outside an executor: the fresh executor's completion clears `Current` out from under the caller. So `execute` snapshots all four `Apartment::Current` attributes (`tenant`, `previous_tenant`, `tenant_override`, `migrating`) before `super` and assigns them back in an `ensure`, for every job whatever its captured tenant. `perform_now`'s rules cannot do this: their nil and already-current branches, and `with_default_tenant`'s fast path, call `super` with no restore scope, so the commonest inline case (`switch("acme") { MyJob.perform_later }` with the inline adapter) would leave the caller with no tenant. Under a backend's executor the restore is a no-op. The tenant the job runs in is always `perform_now`'s. `execute` is a class method, so its override is a nested module prepended to `ActiveJob::Base.singleton_class` in the same `on_load` block.

**What this fixes relative to 1.1.0:**

- **Strict mode:** 1.1.0 stamped `Tenant.current`, so a job created outside a tenant carried the default and raised on the block switch. Nil-means-untouched and `with_default_tenant` remove both raises.
- **Caller state after an inline job:** 1.1.0's `execute` switch restored only `Current.tenant`; the snapshot puts back `tenant_override`, `migrating`, and `previous_tenant` too.
- **v3 branch:** gone. Core is v4-only, so the `defined?(Apartment::Current)` guard and the v3 connection hazard it avoided do not apply.

**Zeitwerk.** `activejob` is not a gemspec dependency. The module must not reference `ActiveJob` constants at load, because a host app with `eager_load = true` and no Active Job eager-loads every file under `lib/apartment/` (`spec/unit/zeitwerk_eager_load_spec.rb`).

## Settings and boot checks

**`config.active_job_tenant_propagation`**, default `false`. When true, the Railtie's `after_initialize` (where `activate!` already runs, after `config/initializers/apartment.rb`) registers `ActiveSupport.on_load(:active_job) { prepend Apartment::Jobs::ActiveJobExtension }`, outside the `rescue ActiveRecord::NoDatabaseError` that wraps `activate!` there, so a boot without a database does not skip it. `on_load` runs the block immediately when Active Job has already loaded, so load order does not matter. The `apartment:install` template lists the setting, commented out, with one line on what it does.

**Boot checks for the companions**, in the same `after_initialize`:

| Loaded | Setting | Result |
|---|---|---|
| `ros-apartment-activejob` | off | Warn: deprecated on 4.x; set the setting, remove the gem |
| `ros-apartment-activejob` | on | Raise `ConfigurationError`: two owners for every job |
| `ros-apartment-sidekiq` | either | Warn: deprecated on 4.x; run the generator, remove the gem |

**Why raise in one case and warn in the others.** With the setting on and the companion still loaded, both switch every Active Job job. That state only exists after someone deliberately turned the setting on, and the fix is one Gemfile line. `ros-apartment-sidekiq` 1.2.0 still works on v4 for native jobs (except under strict mode), so removing it is the user's call; its `ros-apartment >= 1.0` requirement has no upper bound, which is why core, not a new companion release, has to say something.

**Detection:** `Gem.loaded_specs` by gem name, so the check does not depend on load order or constant names.

## Sidekiq generator

**`rails generate apartment:sidekiq`** writes `config/initializers/apartment_sidekiq.rb`, beside the existing `apartment:install` generator (`lib/generators/apartment/`). The file holds the two middleware classes and their registration; the app owns it.

**The client middleware decides who owns a job, at push time; the server middleware obeys the payload.** That keeps one owner per job without the server having to guess.

**Client middleware** (registered in both `configure_client` and `configure_server`, since jobs enqueue jobs):

- **Skip an Active Job job** when `Apartment.config.active_job_tenant_propagation` is on: the extension owns it. Identify it by `job["class"]`, which is `Sidekiq::ActiveJob::Wrapper` (Sidekiq's own adapter) or `ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper` (Rails' former adapter, which Sidekiq keeps as an alias for queued jobs). Not by `job["wrapped"]`: native wrappers set that key too, so the Web UI shows the inner class. When the setting is off, the middleware handles an Active Job job like any other, as the companion did.
- **Stamp `job["apartment"]`** with `Apartment::Current.tenant`, only when it is non-nil, and only when the key is absent.

**Server middleware** (registered before `Sidekiq::Batch::Server` when that is defined, as the companion did):

- **Act on the key, not the job type:** no key or nil, run unchanged; the default tenant, `with_default_tenant`; otherwise `Tenant.switch`. With the setting on, a new Active Job job never carries the key, because the client skipped it.

**`"apartment"` is the companion's key**, so every job it queued is switched correctly after the swap, including Active Job jobs: under `ros-apartment-sidekiq` alone, an Active Job job's tenant lives only in Sidekiq's job hash, which Active Job's `deserialize` never sees. The extension then reads no `"tenant"` and runs the job unchanged inside the middleware's tenant. An app that used `ros-apartment-sidekiq` with Active Job on Sidekiq therefore needs the generated middleware, or a drained queue, before it removes the companion, even when it has no native jobs; the companion's boot warning already points at the generator.

**Generator output** mentions removing `ros-apartment-sidekiq` from the Gemfile when it is present, and that a later version of the template is applied by re-running the generator.

## Companion deprecation

**What "deprecated" means:** deprecated for ros-apartment 4.x, effective when a stable 4.0 ships the replacements. On 3.x both gems stay supported, with correctness and security fixes. No runtime warnings from the companions themselves, and nothing is yanked.

**Now, during the 4.0 alphas:** a note in each README and repo description that looks ahead: "ros-apartment 4.x will replace this gem; on 3.x, keep using it." `ros-apartment-activejob` 1.1.0 already says it will be deprecated; it gains the 3.x sentence. `ros-apartment-sidekiq` gets the note and no release.

**When stable 4.0 ships:** each README names its replacement (the setting, or the generator) and links this doc. Core's [boot checks](#settings-and-boot-checks) reach 4.x apps that still bundle either gem.

## Docs to change

- **`README.md`**, the job section (around line 486): replace the companion list and the 1.0.1 caveat with the setting and the generator; keep the companions for 3.x.
- **`docs/upgrading-to-v4.md`**, Step 5: replace "pass the tenant and switch in `perform`" as the primary advice with the setting and the generator. Keep the explicit pattern as an option, with the record-argument caveat. Say that an app leaving `ros-apartment-sidekiq` runs the generator, or drains its queue first, even if all its jobs are Active Job jobs.
- **`docs/testing.md`**, the job bullet (around line 94): with the setting on, the block form of `perform_enqueued_jobs` keeps the tenant; describe the remaining gap only.
- **`docs/designs/apartment-v4.md`**: correct the native-propagation claims (Core section, Job Middleware, the Railtie's `job_middleware` initializer, Backward Compatibility with apartment-sidekiq) and point here. Done in the PR that adds this doc.
- **`CHANGELOG.md`**: the setting, the generator, the boot checks.

## Testing

**Unit (`spec/unit/`, test adapter, no database):**

- **Capture:** `MyJob.new` inside a switch carries the tenant; outside one carries nil; inside `with_default_tenant` carries the default.
- **Paths:** `perform_enqueued_jobs` with and without a block, inline `perform_now` inside a different tenant.
- **Caller restore through `execute`** (`ActiveJob::Base.execute(job.serialize)` outside an executor): a job whose tenant differs from the caller's, matches it, is the default, and is nil; each leaves the caller's four `Current` attributes as they were, including a non-nil `tenant_override`.
- **Deferred enqueue:** `perform_all_later`, and `enqueue_after_transaction_commit`, from inside a switch that exits before the push.
- **Retries:** `retry_on` re-enqueues with the captured tenant.
- **Strict mode:** jobs captured with nil and with the default both run without raising.
- **Old payloads:** a companion payload with `"tenant" => "<default name>"` and one with a real tenant.
- **Wiring:** setting off, `ActiveJob::Base` is untouched; on, prepended once; each boot-check row.

**Integration (`spec/integration/v4/`, SQLite and PostgreSQL):** a GlobalID argument loads from the job's tenant, the companion's widget test ported: the default and a tenant each hold record id 1 with different names.

**Generator:** the template renders and the file lands. The middleware cases: a native job stamped and switched; an Active Job job skipped by the client with the setting on, stamped with it off; a native job carrying `"wrapped"` still stamped; an Active Job job carrying only `"apartment"` (queued by the companion) switched by the server. Whether the generated middleware is exercised against the real `sidekiq` gem (a `require: false` development dependency) or by calling `#call` directly is the builder's call.

**Unchanged:** `spec/unit/zeitwerk_eager_load_spec.rb` passes with the new file present.

## Risks and follow-ups

- **A job whose tenant was deleted** fails with the adapter's error and is retried by the backend (acts_as_tenant reported 25 Sidekiq retries over three weeks for the same case). Follow-up: raise a typed error the job's own `discard_on`/`retry_on` can handle, as acts_as_tenant 2.3.0 does (`TenantNotFound < ActiveJob::DeserializationError`). Two constraints for that work. It must be raised inside `perform_now`'s rescue scope, or the job's handlers never see it. And it should reuse the elevator's positive classification (`failsafe_error_classes` and `tenant_container_gone?`) rather than pre-check `Tenant.valid?`, whose miss-triggered rebuild is rate-limited to once per 5 s, so a tenant created in another process seconds earlier can read as missing.
- **PostgreSQL with `public` in `persistent_schemas`:** a dropped tenant's job resolves tables through `public` instead of failing. Pre-existing for any code that switches into a dropped tenant; not made worse here.
- **Rails 8.2's `ActiveJob::Attributes`** (main only today) would let the extension declare `attribute :tenant` instead of overriding `serialize` and `deserialize`, and survive continuation resumes. Revisit when 8.2 enters the support matrix.

## Decided here, and left to the builder

**Decided by the maintainer:** Active Job in core, opt-in; Sidekiq through a generator, with no Sidekiq code in core; both companions deprecated for 4.x only after a stable 4.0, still supported on 3.x.

**Decided in this doc** (correct any of these in review):

- **Setting name** `active_job_tenant_propagation`.
- **Module name** `Apartment::Jobs::ActiveJobExtension`, prepended (not included), as both peer gems do.
- **Capture `Current.tenant`, not `Tenant.current`**; nil means run unchanged; default means `with_default_tenant`.
- **Raise** when the setting is on and `ros-apartment-activejob` is loaded; **warn** in the other boot-check rows.
- **`execute` restores the caller's four `Current` attributes by snapshot**, rather than switching by `perform_now`'s rules.
- **Generated Sidekiq middleware defers Active Job jobs** to the extension only when the setting is on. The client makes that call at push time, identifying Active Job by the wrapper class; the server switches whenever `"apartment"` is present, so Active Job jobs the companion queued keep their tenant.
- **No new `ros-apartment-sidekiq` release**; a bounded dependency would not reach apps pinned to 1.2.0.

**Left to the builder:** how the generated middleware is tested; whether the job docs live in a new `docs/jobs.md` or in the README; the exact wording of warnings and generator output.
