# Job Tenant Propagation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship `config.active_job_tenant_propagation` (an opt-in Active Job extension in core) and `rails generate apartment:sidekiq` (a generated Sidekiq middleware pair), with the companion boot checks and docs the design names.

**Architecture:** `Apartment::Jobs::ActiveJobExtension` is prepended to `ActiveJob::Base` from the Railtie's `after_initialize` when the setting is on. It captures `Apartment::Current.tenant` at creation, carries it in the payload's `"tenant"` key, switches in `perform_now`, and restores the caller's `Current` around the class-level `execute`. Sidekiq code lives only in the generator's template, which the app owns.

**Tech Stack:** Ruby 3.3+, Rails 8.1 (Active Job, Active Support executor and `CurrentAttributes`), RSpec, Rails generators. Sidekiq only as an API the template targets; not a dependency.

**Spec:** [docs/designs/job-tenant-propagation.md](../../designs/job-tenant-propagation.md)

## Global Constraints

- Rails floor 8.1 (`activerecord >= 8.1.0, < 8.2`); CI matrix Ruby 3.3/3.4/4.0 x Rails 8.1/main, with main as a canary.
- `activejob` is not a gemspec dependency. No file under `lib/apartment/` references an Active Job constant at load; `spec/unit/zeitwerk_eager_load_spec.rb` must pass unchanged.
- Inside `module Apartment`, write `::ActiveJob` and `::Sidekiq`: the companions define `Apartment::ActiveJob` and `Apartment::Sidekiq`.
- Core never requires or names Sidekiq outside `lib/generators/apartment/sidekiq/`.
- Setting `active_job_tenant_propagation`, default `false`, validated as a boolean.
- Payload keys: Active Job `"tenant"`, always written, nil included; Sidekiq `"apartment"`.
- Active Job wrapper classes, exactly: `Sidekiq::ActiveJob::Wrapper` and `ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper`.
- Companion gem names `ros-apartment-activejob` and `ros-apartment-sidekiq`; their constants `::Apartment::ActiveJob` and `::Apartment::Sidekiq`.
- Configuration failures raise `Apartment::ConfigurationError`; warnings go through `warn('[Apartment] ...')`, as the Railtie's existing warnings do.
- Specs use the parenthesized matcher style the repo's RuboCop config enforces (`expect(x).to(eq(y))`).
- GitHub Releases are the changelog; there is no `CHANGELOG.md`.
- Markdown: one line per paragraph, Oxford comma.
- New commits only; never amend or force-push.

## Review Focus

1. **A Symbol tenant** (`switch(:acme)`, which `HostHash` can produce): the job runs in `"acme"`, and the payload holds the String, since JSON backends would turn a Symbol into a String anyway. Test in Task 1.
2. **A job that raises under inline `execute`:** the caller's four `Current` attributes are restored all the same. Test in Task 2.
3. **An inline job that runs another job inline:** the outer job is back in its own tenant after the inner one finishes. Test in Task 2.
4. **Strict mode plus a companion payload carrying the default tenant's name:** runs through `with_default_tenant` without raising. Test in Task 1.
5. **A caller with no tenant but a `tenant_override`** (`with_tenants_provider` around an inline job): the override survives, even though the tenant (nil) matched the snapshot. Test in Task 2.

---

### Task 1: The extension's capture, payload, and `perform_now` rules

**Files:**
- Create: `lib/apartment/jobs/active_job_extension.rb`
- Create: `spec/support/active_job_support.rb`
- Create: `spec/unit/jobs/active_job_extension_spec.rb`
- Modify: `.github/workflows/ci.yml` (unit job env, beside `RAILTIE_SPEC_REQUIRED`)
- Modify: `spec/CLAUDE.md` ("CI hard-fail flags" list)

**Interfaces:**
- Produces: `Apartment::Jobs::ActiveJobExtension`, prepended to `::ActiveJob::Base`. Instance methods `initialize(...)`, `serialize -> Hash`, `deserialize(job_data) -> void`, `perform_now`. State in `@apartment_tenant`; no public reader.
- Produces: `ActiveJobSupport.install!` (idempotent: prepends the extension to `::ActiveJob::Base`, sets the `:test` adapter and a nil logger, and installs the executor hook below once), and `ActiveJobSupport.executor`, the executor class whose `wrap { }` stands in for a backend's executor.

- [ ] **Step 1: Write `spec/support/active_job_support.rb`**

It reproduces what a booted Rails 8.1 app wires, without booting one. Install an `:execute` around-callback on `ActiveJob::Callbacks.singleton_class` (`prepend: true`) that runs `inner` inside `reloader.wrap`, mirroring activejob-8.1 `railtie.rb`'s `active_job.set_reloader_hook`. Give `reloader` (an `ActiveSupport::Reloader` subclass) an `ActiveSupport::Executor` subclass whose hooks mirror activesupport-8.1 `railtie.rb`'s `active_support.reset_execution_context`: `to_run { ActiveSupport::ExecutionContext.push }`, and `to_complete { ActiveSupport::CurrentAttributes.clear_all; ActiveSupport::ExecutionContext.pop }`. Leave `ExecutionContext.nestable` false, as it is outside a Rails test case; that is the "outside an executor" condition. Cite both Rails files and initializer names in a comment.

- [ ] **Step 2: Write the failing spec**

Self-require `active_job` with the repo's idiom (`rescue LoadError => e; raise if ENV['ACTIVE_JOB_REQUIRED']; warn ...`). Configure Apartment as `spec/unit/tenant_spec.rb` does (`:schema`, `tenants_provider -> { %w[acme globex] }`, `default_tenant 'public'`, a mock adapter). Call `ActiveJobSupport.install!` in `before(:context)`. `SpecJob#perform` records `Apartment::Current.tenant`. The examples, with what each asserts:

- `captures the tenant current when the job is created`: `Tenant.switch('acme') { SpecJob.new }.serialize['tenant'] == 'acme'`.
- `writes the tenant key as nil outside any tenant`: `SpecJob.new.serialize` includes `'tenant' => nil`.
- `captures the default tenant inside with_default_tenant`: `'public'`.
- `writes a Symbol tenant as a String`: created under `switch(:acme)`, `serialize['tenant'] == 'acme'` (Review Focus 1).
- `keeps the tenant through deserialize`, and `reads a payload without the key as nil`.
- `captures at creation for perform_all_later`: jobs built inside `switch('acme')` and passed to `ActiveJob.perform_all_later` outside it are enqueued with `'tenant' => 'acme'`.
- `runs in its tenant through execute outside an executor`: `ActiveJob::Base.execute(payload)` records `'acme'` (the block form of `perform_enqueued_jobs`, and every backend's path).
- `runs in its tenant when flushed`: `ActiveJob::Base.deserialize(payload).perform_now` inside `switch('globex')` records `'acme'`.
- `runs in its tenant inline from another tenant`: `job = Tenant.switch('acme') { SpecJob.new }`, then `Tenant.switch('globex') { job.perform_now }` records `'acme'`, and `Current.tenant` is `'globex'` afterwards.
- `runs a nil job in the ambient context`: through `execute`, records nil; inline inside `switch('globex')`, records `'globex'`.
- `runs a default job through with_default_tenant`: records `'public'`.
- `does not switch a job already in its tenant`: inside `switch('acme')`, with a spy on `Tenant.switch` set after entering, `job.perform_now` records `'acme'` and the spy saw no call.
- `runs nil and default jobs under strict mode without raising`: `default_tenant_switch_allowed = false`; both jobs, through `execute` and inline inside `switch('acme')`.
- `runs companion payloads`: `payload.merge('tenant' => 'public')` under strict mode records `'public'` without raising; `'tenant' => 'acme'` records `'acme'` (Review Focus 4).
- `re-enqueues a retried job with its tenant`: `retry_on RuntimeError, wait: 0, attempts: 2`, created in `'acme'`; the first `execute` fails, the re-enqueued payload carries `'tenant' => 'acme'`, and executing it records `'acme'` again.
- `does not leave its tenant behind when the job raises`: after `execute` of a raising job created in `'acme'`, `Current.tenant` is nil.

- [ ] **Step 3: Run it to verify it fails**

Run: `ACTIVE_JOB_REQUIRED=1 BUNDLE_GEMFILE=gemfiles/rails_8.1_sqlite3.gemfile bundle exec rspec spec/unit/jobs/active_job_extension_spec.rb`
Expected: FAIL with `NameError: uninitialized constant Apartment::Jobs`.

- [ ] **Step 4: Implement the instance side of `Apartment::Jobs::ActiveJobExtension`**

Port the 1.1.0 module's `initialize`, `serialize`, and `deserialize`, capturing `Apartment::Current.tenant` (not `Tenant.current`) and serializing it with `&.to_s`. `perform_now` applies the design's four rules in order: nil -> `super`; equal to `Tenant.default_tenant` by `to_s` -> `Tenant.with_default_tenant { super }`; equal to `Current.tenant` by `to_s` -> `super`; otherwise `Tenant.switch(t) { super }`. Comments carry the why the design gives: capture at creation for deferred enqueue, `perform_now` runs after the executor starts and before arguments load, and nil means ambient.

- [ ] **Step 5: Run it to verify it passes**

Same command. Expected: PASS.

- [ ] **Step 6: Probe**

Replace the capture with `Apartment::Tenant.current` and confirm the strict-mode and `captures nil` examples fail, on their own assertions. Then remove the `with_default_tenant` branch and confirm the strict-mode default example fails with the guard's `ApartmentError`. Restore both.

- [ ] **Step 7: Wire the CI flag**

Add `ACTIVE_JOB_REQUIRED: '1'` to the unit job in `ci.yml`, and a bullet for it in `spec/CLAUDE.md`'s flag list.

- [ ] **Step 8: Commit**

`git commit -m "Jobs: carry the tenant on Active Job jobs (extension, instance side)"`

### Task 2: Restore the caller around inline `execute`

**Files:**
- Modify: `lib/apartment/jobs/active_job_extension.rb` (nested `ClassMethods` and the `prepended` hook)
- Modify: `lib/apartment/tenant.rb` (two `@api private` methods)
- Test: `spec/unit/jobs/active_job_extension_spec.rb`, `spec/unit/tenant_spec.rb`

**Interfaces:**
- Consumes: Task 1's extension and `ActiveJobSupport`.
- Produces: `Apartment::Tenant.capture_current -> Hash` with keys `:tenant`, `:previous_tenant`, `:tenant_override`, and `:migrating`. Also `Apartment::Tenant.restore_current(snapshot) -> nil`: when `Current.tenant` differs from `snapshot[:tenant]` (by `to_s`), it assigns all four inside `run_switch_callbacks(switch_callbacks?)` and assigns them again in an `ensure`, as `restore_tenant` does. When only the other three differ, it assigns them without callbacks. When nothing differs, it does nothing.
- Produces: `ActiveJobExtension::ClassMethods#execute(job_data)`: `capture_current`, then `super`, then `restore_current` in an `ensure`. `ActiveJobExtension.prepended(base)` prepends `ClassMethods` onto `base.singleton_class`.

- [ ] **Step 1: Write the failing examples**

In the extension spec, each runs `ActiveJob::Base.execute(payload)` outside an executor from a caller inside `switch('globex')` that has set `previous_tenant`, `tenant_override` (`%w[x y]`), and `migrating = true`, and asserts all four are unchanged afterwards:
- `restores the caller after a job in another tenant` (job `'acme'`), `... a job in the caller's tenant` (`'globex'`), `... a default job`, and `... a nil job`.
- `re-enters the caller's tenant through the :switch callbacks`: with a recording callback adapter (as in `tenant_spec.rb`'s callback examples), the last `:after` entry is `'globex'`.
- `restores the caller when the job raises` (Review Focus 2).
- `restores tenant_override when the caller has no tenant` (Review Focus 5).
- `leaves the caller alone inside an executor`: `ActiveJobSupport.executor.wrap { Tenant.switch('globex') { ActiveJob::Base.execute(payload) } }` records `'acme'`, and the callback log has no re-entry of `'globex'` after the job's leave. The caller enters its tenant inside the wrap, as a backend's middleware does, because the outer wrap's `to_run` clears `Current` too.
- `returns an inline outer job to its tenant after an inner inline job`: an outer job captured in `'acme'` executes an inner job captured in `'globex'`, then records `Current.tenant`, which is `'acme'` (Review Focus 3).

In `tenant_spec.rb`: `capture_current` returns the four keys, and `restore_current` with an unchanged snapshot runs no callbacks.

- [ ] **Step 2: Run them to verify they fail**

Run: `ACTIVE_JOB_REQUIRED=1 BUNDLE_GEMFILE=gemfiles/rails_8.1_sqlite3.gemfile bundle exec rspec spec/unit/jobs/active_job_extension_spec.rb spec/unit/tenant_spec.rb`
Expected: the restore examples fail with the caller's tenant nil; the `tenant_spec.rb` examples fail with `NoMethodError`.

- [ ] **Step 3: Implement `capture_current`, `restore_current`, `ClassMethods#execute`, and `prepended`**

As the Interfaces block states.

- [ ] **Step 4: Run them to verify they pass**

Same command. Expected: PASS.

- [ ] **Step 5: Probe, and record what the executor does**

Turn `restore_current` into a no-op inside `execute`. Confirm the restore and callback examples fail on the caller's tenant assertion, while `leaves the caller alone inside an executor` still passes. With the no-op in place, print the callback log for the job-in-another-tenant case. The expectation from the Rails 8.1 source is that `to_run`'s `ExecutionContext.push` drops the caller's `Current` without a `reset`, so no leave callback runs for `'globex'`. Task 6 corrects the design's `execute` paragraph to whatever the log shows. Restore the code.

- [ ] **Step 6: Commit**

`git commit -m "Jobs: restore the caller's tenant after an inline job"`

### Task 3: The setting, its wiring, and the companion boot checks

**Files:**
- Modify: `lib/apartment/config.rb` (accessor, default `false`, boolean validation beside `reap_in_test`)
- Modify: `lib/apartment/railtie.rb` (`after_initialize`, two class methods)
- Modify: `lib/generators/apartment/install/templates/apartment.rb`
- Test: `spec/unit/config_spec.rb`, `spec/unit/railtie_spec.rb`, `spec/unit/generator/install_generator_spec.rb`

**Interfaces:**
- Consumes: `Apartment::Jobs::ActiveJobExtension` (Tasks 1 and 2).
- Produces: `Apartment::Config#active_job_tenant_propagation`. `Apartment::Railtie.wire_active_job!`, which registers `ActiveSupport.on_load(:active_job) { prepend(Apartment::Jobs::ActiveJobExtension) }`. `Apartment::Railtie.check_job_companions!(config, loaded_specs: Gem.loaded_specs) -> nil`, which raises or warns per the design's table. `after_initialize` calls `check_job_companions!` first, then `wire_active_job!` when the setting is on, both outside the `rescue ActiveRecord::NoDatabaseError`.

- [ ] **Step 1: Write the failing examples**

- `config_spec.rb`: the default is `false`; `validate!` raises `ConfigurationError` matching `/active_job_tenant_propagation must be true or false/` for `'yes'`.
- `railtie_spec.rb` `.check_job_companions!`, with `loaded_specs` injected and `stub_const('Apartment::ActiveJob', Module.new)` where the companion is required:
  - required, setting on: raises `ConfigurationError` matching `/ros-apartment-activejob/` and `/active_job_tenant_propagation/`.
  - required, setting off: warns to stderr matching `/deprecated/`, `/active_job_tenant_propagation = true/`, and `/remove/i`, and does not raise.
  - bundled but not required, setting on: warns as above, does not raise.
  - `ros-apartment-sidekiq` bundled: warns matching `/rails generate apartment:sidekiq/`.
  - neither: no output.
- `railtie_spec.rb` "job wiring when a Rails application boots", in a subprocess with the same `boot` shape as the isolation-level examples, plus `require 'active_job/railtie'`. Each boot prints `ActiveJob::Base.ancestors.count(Apartment::Jobs::ActiveJobExtension)` and whether `ActiveJob::Base.singleton_class` includes `ClassMethods`:
  - setting off: `0` and `false`.
  - setting on: `1` and `true`.
  - setting on, with `Apartment.activate!` stubbed (before `initialize!`) to raise `ActiveRecord::NoDatabaseError`: prints the "Database not found" warning and still `1`.
- `install_generator_spec.rb`: the initializer includes `# config.active_job_tenant_propagation = true`.

- [ ] **Step 2: Run them to verify they fail**

Run: `RAILTIE_SPEC_REQUIRED=1 BUNDLE_GEMFILE=gemfiles/rails_8.1_sqlite3.gemfile bundle exec rspec spec/unit/config_spec.rb spec/unit/railtie_spec.rb spec/unit/generator/install_generator_spec.rb`
Expected: FAIL (`NoMethodError` for the accessor and the two class methods; the template lacks the line).

- [ ] **Step 3: Implement**

The warnings and the raise message name the gem, the setting or the generator, and say "deprecated on ros-apartment 4.x; on 3.x keep using it". Wording is the builder's call within that. The template line sits with a one-line comment: "Run every Active Job job in the tenant it was created in (replaces ros-apartment-activejob)."

- [ ] **Step 4: Run them to verify they pass**

Same command. Expected: PASS.

- [ ] **Step 5: Probe**

Move the `wire_active_job!` call inside the `NoDatabaseError` rescue, and confirm only the NoDatabaseError boot example fails, printing `0`. Restore it.

- [ ] **Step 6: Commit**

`git commit -m "Jobs: add active_job_tenant_propagation and the companion boot checks"`

### Task 4: Integration: record arguments and deferred enqueue against real databases

**Files:**
- Create: `spec/integration/v4/active_job_tenant_propagation_spec.rb`

**Interfaces:**
- Consumes: `ActiveJobSupport.install!` and `.executor` (Task 1); the extension (Tasks 1 and 2).

- [ ] **Step 1: Write the spec**

Set up the engine and one tenant the way `spec/integration/v4/tenant_switching_spec.rb` does. Create a `widgets` table in the default tenant and in the tenant, each holding id 1 with a different name. `Widget` includes `GlobalID::Identification`, and `GlobalID.app` is set for the spec. `WidgetJob#perform(widget)` records `[Current.tenant, widget.name]`. Examples:
- `loads a record argument from the job's tenant through execute outside an executor`: this is 1.0.1's failure.
- `loads it when the job is flushed`, and `... when performed inline from the default tenant`.
- `runs a job enqueued after commit in the tenant it was created in`: `enqueue_after_transaction_commit = true` on the job class; enqueued inside `switch` inside a transaction; the switch exits before commit. This lives here, not in Task 1, because it needs a real transaction.

- [ ] **Step 2: Run it on SQLite and PostgreSQL**

Run: `bundle exec appraisal rails-8.1-sqlite3 rspec spec/integration/v4/active_job_tenant_propagation_spec.rb`, then `DATABASE_ENGINE=postgresql bundle exec appraisal rails-8.1-postgresql rspec spec/integration/v4/active_job_tenant_propagation_spec.rb`
Expected: PASS on both (the code exists from Tasks 1 and 2).

- [ ] **Step 3: Probe**

Change `perform_now` to switch in an `around_perform` instead, and confirm the record-argument examples fail with the default tenant's widget name. Restore it.

- [ ] **Step 4: Commit**

`git commit -m "Jobs: integration spec for record arguments and after-commit enqueue"`

### Task 5: `rails generate apartment:sidekiq`

**Files:**
- Create: `lib/generators/apartment/sidekiq/sidekiq_generator.rb`
- Create: `lib/generators/apartment/sidekiq/templates/apartment_sidekiq.rb`
- Create: `lib/generators/apartment/sidekiq/USAGE`
- Test: `spec/unit/generator/sidekiq_generator_spec.rb`

**Interfaces:**
- Consumes: `Apartment::Config#active_job_tenant_propagation` (Task 3).
- Produces: `Apartment::SidekiqGenerator < Rails::Generators::Base`, writing `config/initializers/apartment_sidekiq.rb` through `template` (ERB, for the version header). The generated file defines `ApartmentSidekiq::ACTIVE_JOB_WRAPPERS`, `ApartmentSidekiq::ClientMiddleware#call(job_class, job, queue, redis_pool)`, and `ApartmentSidekiq::ServerMiddleware#call(job_instance, job, queue)`. It registers them as `ros-apartment-sidekiq` does: the client in both `configure_client` and `configure_server`, the server `insert_before ::Sidekiq::Batch::Server` when that is defined, else `add`.

- [ ] **Step 1: Check the Sidekiq API the template targets**

Confirm `Sidekiq.configure_client` and `configure_server`, `client_middleware` and `server_middleware`, `chain.add` and `insert_before`, and both middleware `call` signatures against Sidekiq's main branch (`firecrawl developer "sidekiq middleware chain insert_before configure_server"`). Note the commit SHA in the template's header comment.

- [ ] **Step 2: Write the failing spec**

Use the same Rails-generators `LoadError` guard as `install_generator_spec.rb`. Middleware examples render the template, then `load` it with `stub_const('Sidekiq', fake)`, where `fake` records the registration calls. `ApartmentSidekiq` is removed in an `after`.
- `writes config/initializers/apartment_sidekiq.rb` naming the ros-apartment version.
- `says to remove ros-apartment-sidekiq` when `Gem.loaded_specs` has it, and that re-running the generator applies a later template.
- `registers the client on both sides and the server before Sidekiq::Batch::Server` (when stubbed), else with `add`.
- Client: stamps `'apartment' => 'acme'` inside `switch('acme')`; adds no key outside a tenant; keeps an existing `'apartment'`; stamps an Active Job wrapper job with the setting on and with it off.
- Server, native job: `'apartment' => 'acme'` runs the block in `'acme'`; the default tenant's name runs under strict mode without raising; no key runs with `Current.tenant` nil and no `Tenant.switch`.
- Server, setting on: `'class' => 'Sidekiq::ActiveJob::Wrapper'`, `'args' => [{ 'tenant' => 'acme' }]`, and `'apartment' => 'acme'` runs the block without `Tenant.switch`; the same holds for the Rails wrapper name, and for `'tenant' => nil`.
- Server, setting on, a companion-queued job (wrapper class, `args.first` without `'tenant'`, `'apartment' => 'acme'`): switches to `'acme'`.
- Server, setting off, wrapper class with both keys: switches on `'apartment'`.
- Server, a native job carrying `'wrapped' => 'SomeJob'`: treated as native and switched.
- `raises on load when ros-apartment-sidekiq is loaded`: with `stub_const('Apartment::Sidekiq', Module.new)`, `load` raises matching `/ros-apartment-sidekiq/`.

- [ ] **Step 3: Run it to verify it fails**

Run: `BUNDLE_GEMFILE=gemfiles/rails_8.1_sqlite3.gemfile bundle exec rspec spec/unit/generator/sidekiq_generator_spec.rb`
Expected: FAIL with `cannot load such file` for the generator.

- [ ] **Step 4: Implement the generator, template, and USAGE**

The server's defer test is `Apartment.config&.active_job_tenant_propagation && ACTIVE_JOB_WRAPPERS.include?(job['class']) && job['args']&.first.is_a?(Hash) && job['args'].first.key?('tenant')`. Otherwise it acts on `job['apartment']` with the nil, default, and switch rules. Comments in the template say why the client stamps Active Job jobs too (rolling deploys with the companion) and why the server keys on the wrapper class, not `wrapped`.

- [ ] **Step 5: Run it to verify it passes**

Same command. Expected: PASS.

- [ ] **Step 6: Probe**

Drop the `key?('tenant')` condition, and confirm only the companion-queued example fails. Then make the client skip wrapper jobs, and confirm the two "stamps an Active Job wrapper job" examples fail. Restore both.

- [ ] **Step 7: Commit**

`git commit -m "Jobs: add the apartment:sidekiq generator"`

### Task 6: Docs

**Files:**
- Modify: `README.md` ("Background Workers", around line 470)
- Modify: `docs/upgrading-to-v4.md` (Step 5)
- Modify: `docs/testing.md` (job bullet, around line 94)
- Modify: `docs/designs/job-tenant-propagation.md`
- Modify: `lib/apartment/CLAUDE.md` (file guide), `CLAUDE.md` (Key Patterns, one bullet)

- [ ] **Step 1: README**

Keep the block-switch example. Replace the companion list and the 1.0.1 paragraph with the setting, a line on what it covers (the app's jobs, `deliver_later`, and Active Storage, on every backend), and the generator command for native Sidekiq jobs. Add a line that on 3.x the companions remain the supported path. Link the upgrade guide.

- [ ] **Step 2: Upgrade guide, Step 5**

Lead with the setting and the generator. Keep the explicit pass-and-switch pattern as an option, with the record-argument caveat. Name both migrations: leaving `ros-apartment-activejob` (remove it, turn the setting on), and leaving `ros-apartment-sidekiq` (run the generator in the same deploy, or drain the queue first, even when every job is an Active Job job). Remove `Sidekiq::CurrentAttributes.persist("Apartment::Current")` workarounds, and say why.

- [ ] **Step 3: testing.md**

With the setting on, both forms of `perform_enqueued_jobs` keep the tenant; describe only the gap that remains with it off.

- [ ] **Step 4: Design doc**

- Status line: built, with the PR number.
- `execute` paragraph: replace the claim that the executor's reset runs `leave_tenant_on_reset` for the caller with what Task 2's probe showed.
- "Docs to change": the CHANGELOG bullet becomes the release's GitHub Release notes.
- Testing section: after-commit enqueue moved to integration.
- "Left to the builder": record the calls made. Middleware tested by calling `#call` against a stubbed `Sidekiq`, not the real gem. Job docs in the README and upgrade guide, not a new `docs/jobs.md`.

- [ ] **Step 5: Agent guides**

Add `jobs/active_job_extension.rb` to `lib/apartment/CLAUDE.md`'s file guide, and one Key Patterns bullet to `CLAUDE.md` pointing at the design.

- [ ] **Step 6: Commit**

`git commit -m "Docs: job tenant propagation in the README, upgrade guide, and testing guide"`

### Task 7: Gates and the PR

- [ ] **Step 1: Lint**

Run: `bundle update rubocop rubocop-rspec rubocop-rails rubocop-performance rubocop-rake rubocop-thread_safety && bundle exec rubocop <every changed .rb file>`
Expected: `no offenses detected`.

- [ ] **Step 2: Unit suites**

Run: `bundle exec rspec spec/unit/`, then `ACTIVE_JOB_REQUIRED=1 RAILTIE_SPEC_REQUIRED=1 CONNECTION_HANDLING_REQUIRED=1 BUNDLE_GEMFILE=gemfiles/rails_8.1_sqlite3.gemfile bundle exec rspec spec/unit/`, then `ACTIVE_JOB_REQUIRED=1 BUNDLE_GEMFILE=gemfiles/rails_main_sqlite3.gemfile bundle exec rspec spec/unit/jobs/`
Expected: 0 failures in each. The plain bundle skips the job specs with a warning; Rails main is the canary, so report a failure there rather than block on it.

- [ ] **Step 3: Integration suites and eager load**

Run: `bundle exec appraisal rails-8.1-sqlite3 rspec spec/integration/v4/`, `DATABASE_ENGINE=postgresql bundle exec appraisal rails-8.1-postgresql rspec spec/integration/v4/`, and `bundle exec rspec spec/unit/zeitwerk_eager_load_spec.rb`
Expected: 0 failures.

- [ ] **Step 4: Open the PR**

Title: `Jobs: Active Job tenant propagation in core, and a Sidekiq generator`. The body follows the design's Summary and lists the release-note lines (the setting, the generator, and the boot checks). Wait for CI green, and account for every review thread before asking for the merge.
