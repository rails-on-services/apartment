# frozen_string_literal: true

require 'active_support/notifications'

module Apartment
  # Thin wrapper around ActiveSupport::Notifications. All events are namespaced
  # *.apartment; see docs/observability.md for the authoritative event catalog.
  module Instrumentation
    def self.instrument(event, payload = {}, &block)
      event_name = "#{event}.apartment"
      if block
        ActiveSupport::Notifications.instrument(event_name, payload, &block)
      else
        ActiveSupport::Notifications.instrument(event_name, payload) {}
      end
    end

    # For events fired after the state they describe has changed: a pool built and
    # tracked (pool_create), a pool already evicted (evict), a breach already
    # allowed (cap_unmet), a tenant migration already failed and captured
    # (migrate_tenant_failed). ActiveSupport::Notifications re-raises a
    # subscriber's error into the instrumenting caller once every subscriber has
    # run; here that caller is a request resolving its pool, an admission scan, a
    # reaper pass, or the Migrator, and the raise cannot undo the change, only
    # fail that work. So a StandardError is warned instead. Process-control
    # exceptions still propagate, and the warn is nested-rescued so a broken
    # $stderr (IOError is a StandardError) cannot re-escape. Every other event
    # still raises, so a subscriber bug elsewhere stays loud.
    def self.instrument_isolated(event, payload = {})
      instrument(event, payload)
    rescue StandardError => e
      begin
        warn "[Apartment::Instrumentation] #{event}.apartment subscriber raised #{e.class}: #{e.message}"
      rescue StandardError
        nil
      end
      nil
    end
  end
end
