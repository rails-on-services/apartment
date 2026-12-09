# frozen_string_literal: true

require 'zlib'

module Apartment
  # One Apartment migration pass at a time per primary database, across processes.
  #
  # Rails' generated bin/docker-entrypoint runs db:prepare on every container boot, so
  # several processes can reach the tenant pass at once, and tenant migrations run with
  # Rails' own advisory lock disabled (it is database-wide and would serialize the
  # Migrator's threads). This lock restores the guarantee for the pass as a whole, the
  # way Rails' Migrator#with_advisory_lock does for the primary: a non-blocking try that
  # raises ActiveRecord::ConcurrentMigrationError on contention.
  #
  # The Migrator calls acquire! only once a context actually has work, so a pass that
  # finds nothing pending never takes the lock and concurrent no-op boots never contend.
  # The lock lives on its own connection, built from the primary's config at the start
  # of the pass: a pooled connection is owned by the thread that checked it out, and
  # acquire! can run on any Migrator thread while release runs on the caller's.
  #
  # Scope: cooperating Apartment Migrator runs against one primary database. It does not
  # cover adapters without advisory locks (SQLite), configs with advisory_locks: false
  # (transaction-mode poolers), or writers that are not the Migrator. See
  # docs/designs/v4-migrations.md, "Why no per-schema advisory locks?".
  class MigrationLock
    # Distinct from Rails' MIGRATOR_SALT, so this lock and Rails' own lock on the
    # primary never contend. Below 2**31, so salt * crc32 fits a signed 64-bit id.
    SALT = 1_617_207_391

    def initialize(db_config)
      @db_config = db_config
      @mutex = Mutex.new
      @state = :idle
    end

    def acquire!
      @mutex.synchronize do
        case @state
        when :held, :unsupported then return
        when :contended then raise(contended_error)
        end

        take_lock
      end
    end

    def release
      @mutex.synchronize do
        return unless @state == :held

        begin
          @connection.release_advisory_lock(@lock_id)
        rescue StandardError => e
          # Ending the session below releases a session-level lock anyway.
          warn("[Apartment::MigrationLock] release failed: #{e.class}: #{e.message}")
        ensure
          @connection.disconnect!
          @connection = nil
          @state = :idle
        end
      end
    end

    private

    def take_lock
      connection = @db_config.new_connection
      @state = lock_state(connection)
      if @state == :held
        @connection = connection
      else
        connection.disconnect!
      end
      raise(contended_error) if @state == :contended
    end

    # :held, :contended, or :unsupported. A raise (the database unreachable, say)
    # disconnects and leaves @state :idle, so a later context retries.
    def lock_state(connection)
      return :unsupported unless connection.advisory_locks_enabled?

      @lock_id = SALT * Zlib.crc32(connection.current_database)
      connection.get_advisory_lock(@lock_id) ? :held : :contended
    rescue StandardError
      connection.disconnect!
      raise
    end

    def contended_error
      ActiveRecord::ConcurrentMigrationError.new(
        'Cannot migrate: another Apartment migration pass holds the lock on this database. ' \
        'Run tenant migrations from one process; see the README, "Concurrent migration runs".'
      )
    end
  end
end
