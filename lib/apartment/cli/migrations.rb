# frozen_string_literal: true

require 'thor'

module Apartment
  class CLI < Thor
    class Migrations < Thor
      # The raised Thor::Error message is the low-context surface a monitor or
      # CI-log tail captures even when the stdout summary is dropped/unindexed.
      # Name a few failed tenants there (capped, so a 600-tenant run does not
      # produce a wall of text); the full per-tenant detail is in the summary
      # and in the migrate_tenant_failed.apartment events.
      FAILED_TENANTS_PREVIEW = 5

      def self.exit_on_failure? = true

      desc 'migrate [TENANT]', 'Run migrations for tenants'
      long_desc <<~DESC
        Without arguments, migrates all tenants (primary DB first, then tenants
        from tenants_provider). With a TENANT argument, migrates only that tenant.

        Uses Apartment::Migrator for both paths, preserving RBAC role wrapping,
        advisory lock management, and instrumentation. Single-tenant mode
        migrates only the named tenant (not the primary/default schema).
      DESC
      # Thor :numeric handles large integers (e.g. 20260401000000 timestamps) correctly.
      method_option :version, type: :numeric, desc: 'Target migration version (also reads ENV VERSION)'
      method_option :threads, type: :numeric, desc: 'Override parallel_migration_threads from config'
      def migrate(tenant = nil)
        require('apartment/migrator')

        if tenant
          migrate_single(tenant)
        else
          migrate_all
        end
      end

      desc 'rollback [TENANT]', 'Rollback migrations for tenants'
      long_desc <<~DESC
        Without arguments, rolls back all tenants sequentially.
        With a TENANT argument, rolls back only that tenant.
      DESC
      method_option :step, type: :numeric, default: 1, desc: 'Number of steps to rollback'
      def rollback(tenant = nil)
        if tenant
          rollback_single(tenant)
        else
          rollback_all
        end
      end

      private

      def migrate_single(tenant)
        migrator = Apartment::Migrator.new(version: resolve_version)
        result = migrator.migrate_one(tenant)
        if result.status == :failed
          raise(Thor::Error, "Migration failed for #{tenant}: #{result.error&.class}: #{result.error&.message}")
        end

        say("Migrated tenant: #{tenant} (#{result.status}, #{result.duration.round(2)}s)")
      end

      def migrate_all
        threads = options[:threads] || Apartment.config.parallel_migration_threads
        migrator = Apartment::Migrator.new(threads: threads, version: resolve_version)
        result = migrator.run
        say(result.summary)

        trigger_schema_dump if result.success?
        raise(Thor::Error, migration_failure_message(result.failed)) unless result.success?
      end

      def migration_failure_message(failures)
        names = failures.map(&:tenant)
        shown = names.first(FAILED_TENANTS_PREVIEW)
        more = names.size - shown.size
        suffix = more.positive? ? ", and #{more} more" : ''
        "Migration failed for #{names.size} tenant(s): #{shown.join(', ')}#{suffix} (see summary above)"
      end

      # Rollback bypasses the Migrator's parallelism and Result tracking but
      # respects ddl_role for RBAC (rollback is DDL, same as migrate).
      def rollback_single(tenant)
        step = options[:step]
        say("Rolling back tenant: #{tenant} (#{step} step(s))")
        with_migration_role do
          Apartment::Tenant.switch(tenant) do
            ActiveRecord::Base.connection_pool.migration_context.rollback(step)
          end
        end
        say('  done')
      end

      def rollback_all
        tenants = Apartment.tenant_names
        failed = []
        tenants.each do |t|
          rollback_single(t)
        rescue StandardError => e
          warn("  FAILED: #{e.message}")
          failed << t
        end
        return if failed.empty?

        raise(Thor::Error, "Rollback failed for #{failed.size} tenant(s): #{failed.join(', ')}")
      end

      def with_migration_role(&)
        Apartment::Migrator.with_migration_role(&)
      end

      # VERSION as Rails reads it: empty means latest, 0 means zero, and a malformed value raises
      # before anything migrates. A bare to_i would read a typo as zero and revert every tenant.
      def resolve_version
        return options[:version] if options[:version]

        ActiveRecord::Tasks::DatabaseTasks.check_target_version
        ActiveRecord::Tasks::DatabaseTasks.target_version
      end

      def trigger_schema_dump
        return unless defined?(ActiveRecord) && ActiveRecord.dump_schema_after_migration
        return unless defined?(Rake::Task) && Rake::Task.task_defined?('db:schema:dump')

        Rake::Task['db:schema:dump'].reenable
        Rake::Task['db:schema:dump'].invoke
      end
    end
  end
end
