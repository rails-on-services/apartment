# frozen_string_literal: true

require 'spec_helper'

RSpec.describe(Apartment::Instrumentation) do
  describe '.instrument' do
    it 'publishes switch.apartment events' do
      events = []
      ActiveSupport::Notifications.subscribe('switch.apartment') { |event| events << event }

      described_class.instrument(:switch, tenant: 'acme', previous_tenant: 'public')

      expect(events.size).to(eq(1))
      expect(events.first.payload).to(include(tenant: 'acme', previous_tenant: 'public'))
    ensure
      ActiveSupport::Notifications.unsubscribe('switch.apartment')
    end

    it 'publishes create.apartment events' do
      events = []
      ActiveSupport::Notifications.subscribe('create.apartment') { |event| events << event }

      described_class.instrument(:create, tenant: 'new_tenant')

      expect(events.size).to(eq(1))
      expect(events.first.payload[:tenant]).to(eq('new_tenant'))
    ensure
      ActiveSupport::Notifications.unsubscribe('create.apartment')
    end

    it 'forwards blocks and returns block result' do
      events = []
      ActiveSupport::Notifications.subscribe('switch.apartment') { |event| events << event }

      result = described_class.instrument(:switch, tenant: 'acme') { 'block_result' }

      expect(result).to(eq('block_result'))
      expect(events.size).to(eq(1))
    ensure
      ActiveSupport::Notifications.unsubscribe('switch.apartment')
    end

    it 'publishes evict.apartment events' do
      events = []
      ActiveSupport::Notifications.subscribe('evict.apartment') { |event| events << event }

      described_class.instrument(:evict, tenant: 'old', reason: :idle)

      expect(events.first.payload).to(include(tenant: 'old', reason: :idle))
    ensure
      ActiveSupport::Notifications.unsubscribe('evict.apartment')
    end
  end

  # ActiveSupport::Notifications re-raises a subscriber's error into whoever
  # instrumented. For an event fired after the state it describes has changed,
  # that fails unrelated work without undoing anything.
  describe '.instrument_isolated' do
    let(:events) { [] }

    before { allow(described_class).to(receive(:warn)) }

    after { ActiveSupport::Notifications.unsubscribe('pool_create.apartment') }

    it 'warns instead of raising, and every other subscriber still gets the event' do
      ActiveSupport::Notifications.subscribe('pool_create.apartment') { raise('subscriber blew up') }
      ActiveSupport::Notifications.subscribe('pool_create.apartment') { |event| events << event }

      expect { described_class.instrument_isolated(:pool_create, tenant: 'acme:writing') }.not_to(raise_error)

      expect(events.map(&:payload)).to(eq([{ tenant: 'acme:writing' }]))
      expect(described_class).to(have_received(:warn)
        .with(/pool_create\.apartment subscriber raised RuntimeError: subscriber blew up/))
    end

    it 'does not let a failing warn escape either' do
      ActiveSupport::Notifications.subscribe('pool_create.apartment') { raise('subscriber blew up') }
      allow(described_class).to(receive(:warn).and_raise(IOError, 'closed stream'))

      expect { described_class.instrument_isolated(:pool_create, tenant: 'acme:writing') }.not_to(raise_error)
    end
  end
end
