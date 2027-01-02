# Apartment Elevators - Middleware Design

**Key files**: `lib/apartment/elevators/*.rb`

## Purpose

Elevators are Rack middleware that automatically detect tenant from HTTP requests and establish tenant context before application code runs.

**Name metaphor**: Like elevators transport you between building floors, these middleware transport requests between tenant contexts.

## Design Decision: Why Middleware?

**Problem**: Manual tenant switching in controllers is error-prone. Easy to forget, creates boilerplate.

**Solution**: Rack middleware intercepts all requests, switches tenant automatically based on request attributes.

**Trade-off**: Adds middleware overhead (minimal) but eliminates entire class of bugs.

## Critical Positioning Requirement

**Rule**: Elevators MUST run before session/authentication middleware.

**Why**: Session data is tenant-specific. Loading session before establishing tenant context causes data leakage.

**Default position**: The Railtie auto-inserts the elevator after `ActionDispatch::Callbacks`, which places it before cookies, sessions, and auth in both full and API-only mode.

**How to verify**: `Rails.application.middleware` lists order. Elevator should appear after `ActionDispatch::Callbacks` and before `ActionDispatch::Session` / `Warden::Manager`.

**See**: Configuration examples in README.md

## Available Elevator Strategies

**Files**: All in `lib/apartment/elevators/`

### Subdomain Elevator

**File**: `subdomain.rb`

**Strategy**: Extract first subdomain as tenant name.

**Why PublicSuffix gem?**: Handles international TLDs correctly. `example.co.uk` has TLD `.co.uk`, not just `.uk`.

**Exclusion mechanism**: Configurable list of ignored subdomains (www, admin, api). Returns nil for excluded, which uses default tenant.

**Why class-level exclusions?**: Shared across all instances. Set once in initializer.

### Domain Elevator

**File**: `domain.rb`

**Strategy**: Use domain name (excluding www and TLD) as tenant.

**Use case**: When domain itself identifies tenant (acme.com vs widgets.com), not subdomain.

### Host Elevator

**File**: `host.rb`

**Strategy**: Use full hostname as tenant name.

**Ignored subdomains**: Optional configuration to strip www/app from beginning.

**Use case**: Custom domains where full hostname matters.

### HostHash Elevator

**File**: `host_hash.rb`

**Strategy**: Direct hash mapping from hostname to tenant name.

**Why needed?**: When hostname→tenant mapping is arbitrary or complex.

**Trade-off**: Requires explicit configuration per tenant. Not dynamic.

### Generic Elevator

**File**: `generic.rb`

**Purpose**: Base class for custom elevators. Accept Proc for inline logic or subclass for complex scenarios.

**Extension point**: Override `parse_tenant_name(request)` method.

**See**: Examples in file comments

## Design Patterns

### Why Return nil for Excluded?

Returning nil (not default_tenant name) allows Apartment core to handle fallback logic. Separation of concerns.

### Why Does the Tenant Last Until the Body Closes?

A Rack server iterates the response body after the whole middleware stack has returned, so a body that does its work lazily (a streamed template, an `Enumerator`, `ActionController::Live`) runs its queries after the elevator's `call` has returned. The elevator therefore keeps the request's tenant entered until Rack closes the body, the same lifetime Rails' Executor uses. `ActionController::Live` is the sharpest case: its streaming thread shares the request's `CurrentAttributes` instance, so restoring the tenant when `call` returns would take it away from a stream that is still writing.

If the application raises, the tenant is restored before the error leaves the elevator, so it never bleeds into error handling or the next request.

The `tenant=` log tag (`active_record_log`) lasts as long as the tenant: lines logged while the body streams carry it, and closing the body removes it.

**The body must be closed on the thread or fiber that called the app.** Closing it restores the tenant for whichever thread or fiber runs the close: `Apartment::Current`, like every `CurrentAttributes`, and the log tag both live in `ActiveSupport::IsolatedExecutionState`, which is per thread under `:thread` isolation and per fiber under `:fiber`. Puma calls the app and closes the body on the same thread. A server that closed the body on another fiber would, under `:fiber` isolation, restore that fiber's tenant and leave the request's own entered. Rails' Executor has the same requirement, since its state is per thread or fiber too and it completes when the response finishes, as do the request log tags `Rails::Rack::Logger` pushes.

### Why Rack::Request Object?

Standard interface. Access to host, headers, session, cookies. Database-independent.

## Request Lifecycle

**Sequence**:
1. Rack request enters application
2. Elevator middleware intercepts (positioned early)
3. Calls `parse_tenant_name(request)` - strategy determines tenant
4. Calls `Apartment::Tenant.switch_and_hold(tenant) { @app.call(env) }`, which enters the tenant (running the `:switch` callbacks) and leaves it entered when the app returns
5. Application processes in tenant context
6. Wraps the response body in a `Rack::BodyProxy`; the server iterates the body (still in the tenant) and closes it on the same thread or fiber, and the close removes the `tenant=` log tag and restores the previous tenant, running the `:switch` callbacks

**Critical**: if the application raises in step 5, the tenant is restored before the error propagates. Why? Prevent tenant leakage.

## Performance Considerations

### Caching Tenant Lookups

If `parse_tenant_name` does database queries, consider caching:
- Subdomain→tenant mapping cached for 5-10 minutes
- Invalidate cache when tenants created/deleted

**Why needed?**: Elevator runs on EVERY request. Database query per request adds latency.

**Not implemented in v3**: Users must implement caching in custom elevators.

### Why Not Cache in Gem?

Different applications have different caching strategies (Redis, Memcached, Rails.cache). Prescribing one limits flexibility.

## Error Handling Philosophy

**Default behavior**: Exceptions propagate. TenantNotFound crashes request.

**Rationale**: Better to show error than serve wrong data or default data without user realizing.

**Alternative**: Custom elevator can rescue and return 404/redirect.

**See**: docs/adapters.md for error hierarchy

## Extension Points

### Creating Custom Elevators

**Two approaches**:

1. **Inline Proc**: For simple logic, pass Proc to Generic
2. **Subclass**: For complex logic, override `parse_tenant_name`

**When to subclass**:
- Multi-strategy fallback (header → session → subdomain)
- Database lookups with caching
- Complex validation/transformation logic

**See**: `generic.rb` for base implementation

### Common Custom Patterns

**Header-based**: API requests with `X-Tenant-ID` header
**Session-based**: Tenant selected in login flow, stored in session
**API key-based**: Database lookup from authentication token
**Hybrid**: Try multiple strategies in priority order

## Common Pitfalls

### Pitfall: Elevator After Session Middleware

**Symptom**: Wrong tenant's session data appearing

**Cause**: Session loaded before tenant switched

**Fix**: Verify elevator appears after `ActionDispatch::Callbacks` and before session middleware via `Rails.application.middleware`

### Pitfall: Database Queries in parse_tenant_name

**Symptom**: Slow request times, database overload

**Cause**: Query on every request without caching

**Fix**: Implement caching layer

### Pitfall: Not Handling Exclusions

**Symptom**: www.example.com creates "www" tenant, admin pages switch tenants

**Cause**: No exclusion configuration

**Fix**: Configure `excluded_subdomains`

### Pitfall: Returning Tenant Name That Doesn't Exist

**Symptom**: TenantNotFound errors

**Cause**: No validation before switching

**Fix**: Add existence check in custom elevator or handle error

## Testing Elevators

**Challenge**: Elevators are middleware, not models/controllers.

**Solution**: Use `Rack::MockRequest` to simulate requests with different hosts.

**Pattern**: Have the downstream app record `Apartment::Current.tenant`, assert on it, then close the response body to release the tenant. The elevator enters through `Apartment::Tenant.switch_and_hold`, not `switch`, so a mock of `switch` never sees a request.

**See**: `spec/unit/elevators/` for examples

## Integration with Background Jobs

**Important**: Elevators only affect web requests. Background jobs need separate tenant handling.

**Solution**: Carry the tenant on the job. Turn on `config.active_job_tenant_propagation` for Active Job jobs, and run `rails generate apartment:sidekiq` for native Sidekiq jobs. See [Background Workers](../README.md#background-workers).

**Why separate?**: Jobs aren't HTTP requests. No Rack middleware involved.

## Multi-Elevator Setup

**Possible but discouraged**: Multiple elevators in middleware stack.

**Why discouraged**: Last elevator wins. Complex, hard to debug.

**Alternative**: Single custom elevator with multi-strategy logic.

## References

- Generic base: `lib/apartment/elevators/generic.rb`
- Subdomain implementation: `lib/apartment/elevators/subdomain.rb`
- Domain implementation: `lib/apartment/elevators/domain.rb`
- Host implementations: `lib/apartment/elevators/host.rb`, `host_hash.rb`
- First subdomain: `lib/apartment/elevators/first_subdomain.rb`
- Rack middleware: https://github.com/rack/rack/wiki/Middleware
- PublicSuffix gem: https://github.com/weppos/publicsuffix-ruby
