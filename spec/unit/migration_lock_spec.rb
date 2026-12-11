# frozen_string_literal: true

require 'spec_helper'
require_relative '../../lib/apartment/migration_lock'

RSpec.describe(Apartment::MigrationLock) do
  subject(:lock) { described_class.new(db_config) }

  # The held set stands in for the database's lock table, shared between the
  # sessions that DatabaseConfig#new_connection opens.
  let(:held) { Set.new }
  let(:connections) { [] }
  let(:advisory_locks) { true }
  let(:db_config) do
    config = double('db_config')
    allow(config).to(receive(:new_connection)) { new_session.tap { connections << _1 } }
    config
  end

  def new_session
    session = double('connection', advisory_locks_enabled?: advisory_locks,
                                   current_database: 'app_production', disconnect!: nil)
    allow(session).to(receive(:get_advisory_lock)) { |id| !held.add?(id).nil? }
    allow(session).to(receive(:release_advisory_lock)) { |id| !held.delete?(id).nil? }
    session
  end

  describe '#acquire!' do
    it 'takes the lock on its own connection' do
      lock.acquire!

      expect(held.size).to(eq(1))
      expect(connections.size).to(eq(1))
      expect(connections.first).not_to(have_received(:disconnect!))
    end

    it 'is idempotent: a second call neither reconnects nor re-locks' do
      lock.acquire!
      lock.acquire!

      expect(connections.size).to(eq(1))
      expect(connections.first).to(have_received(:get_advisory_lock).once)
    end

    it "uses an id distinct from Rails' own migration lock on the same database" do
      lock.acquire!

      rails_id = ActiveRecord::Migrator::MIGRATOR_SALT * Zlib.crc32('app_production')
      expect(held.to_a).not_to(include(rails_id))
      expect(held.first.bit_length).to(be <= 63)
    end

    it 'raises ConcurrentMigrationError when another session holds the lock, and disconnects' do
      described_class.new(db_config).acquire!

      expect { lock.acquire! }.to(raise_error(ActiveRecord::ConcurrentMigrationError, /another Apartment migration/))
      expect(connections.last).to(have_received(:disconnect!))
    end

    it 'keeps raising after contention without opening another connection' do
      described_class.new(db_config).acquire!
      expect { lock.acquire! }.to(raise_error(ActiveRecord::ConcurrentMigrationError))

      expect { lock.acquire! }.to(raise_error(ActiveRecord::ConcurrentMigrationError))
      expect(connections.size).to(eq(2))
    end

    it 'disconnects and retries on the next call when taking the lock raises' do
      allow(db_config).to(receive(:new_connection)) do
        new_session.tap do |session|
          allow(session).to(receive(:get_advisory_lock).and_raise(StandardError, 'unreachable')) if connections.empty?
          connections << session
        end
      end

      expect { lock.acquire! }.to(raise_error(StandardError, 'unreachable'))
      expect(connections.first).to(have_received(:disconnect!))
      expect { lock.acquire! }.not_to(raise_error)
      expect(held.size).to(eq(1))
    end

    context 'when the connection has advisory locks off (advisory_locks: false, or SQLite)' do
      let(:advisory_locks) { false }

      it 'takes no lock and does not raise' do
        expect { lock.acquire! }.not_to(raise_error)
        expect(held).to(be_empty)
        expect(connections.first).to(have_received(:disconnect!))
      end

      it 'does not open a second connection on a later call' do
        lock.acquire!
        lock.acquire!

        expect(connections.size).to(eq(1))
      end
    end

    it 'serializes concurrent callers in one process onto one lock' do
      Array.new(4) { Thread.new { lock.acquire! } }.each(&:join)

      expect(connections.size).to(eq(1))
      expect(held.size).to(eq(1))
    end
  end

  describe '#release' do
    it 'releases the lock and disconnects, so another session can take it' do
      lock.acquire!
      lock.release

      expect(held).to(be_empty)
      expect(connections.first).to(have_received(:disconnect!))
      expect { described_class.new(db_config).acquire! }.not_to(raise_error)
    end

    it 'does nothing when the lock was never acquired' do
      expect { lock.release }.not_to(raise_error)
      expect(connections).to(be_empty)
    end

    it 'warns and still disconnects when releasing raises' do
      lock.acquire!
      allow(connections.first).to(receive(:release_advisory_lock).and_raise(StandardError, 'gone'))

      expect { lock.release }.to(output(/release failed.*gone/).to_stderr)
      expect(connections.first).to(have_received(:disconnect!))
    end
  end
end
