# frozen_string_literal: true

require 'spec_helper'
require 'rack'
require 'active_support/broadcast_logger'
require 'active_support/tagged_logging'
require 'apartment/elevators/generic'

RSpec.describe('Apartment::Tenant.switch tagged logging') do
  let(:output) { StringIO.new }
  let(:logger) { ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(output)) }

  def line_for(message) = output.string.lines.find { |line| line.include?(message) }

  # Provide a minimal Rails.logger for unit testing without booting Rails.
  before do
    stub_const('Rails', Module.new) unless defined?(Rails)
    unless Rails.respond_to?(:logger)
      Rails.define_singleton_method(:logger) { @_test_logger }
      Rails.define_singleton_method(:logger=) { |l| @_test_logger = l }
    end
    @original_logger = Rails.logger
    Rails.logger = logger
  end

  after do
    Rails.logger = @original_logger
  end

  context 'when active_record_log is true' do
    before do
      Apartment.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.active_record_log = true
      end
    end

    it 'tags log output with the tenant name during the switch block' do
      Apartment::Tenant.switch('acme') do
        Rails.logger.info('inside switch')
      end

      expect(output.string).to(include('[tenant=acme]'))
      expect(output.string).to(include('inside switch'))
    end

    it 'removes the tag after the switch block completes' do
      Apartment::Tenant.switch('acme') do
        Rails.logger.info('inside')
      end

      output.truncate(0)
      output.rewind
      Rails.logger.info('outside')

      expect(output.string).not_to(include('[tenant=acme]'))
    end

    it 'handles nested switches with correct tags' do
      Apartment::Tenant.switch('acme') do
        Apartment::Tenant.switch('widgets') do
          Rails.logger.info('inner')
        end
        Rails.logger.info('outer')
      end

      lines = output.string.split("\n")
      expect(lines[0]).to(include('[tenant=widgets]'))
      expect(lines[0]).to(include('inner'))
      expect(lines[1]).to(include('[tenant=acme]'))
      expect(lines[1]).not_to(include('[tenant=widgets]'))
    end

    it 'keeps the tag after switch_and_hold returns, until release runs' do
      _result, release = Apartment::Tenant.switch_and_hold('acme') {}
      Rails.logger.info('held')
      release.call
      Rails.logger.info('released')

      expect(line_for('held')).to(include('[tenant=acme]'))
      expect(line_for('released')).not_to(include('tenant='))
    end

    it 'removes the tag when the switch_and_hold block raises' do
      expect { Apartment::Tenant.switch_and_hold('acme') { raise('boom') } }.to(raise_error(RuntimeError, 'boom'))
      Rails.logger.info('after raise')

      expect(line_for('after raise')).not_to(include('tenant='))
    end

    # :switch callbacks run outside the tag: entering before it is pushed,
    # leaving after it is popped.
    context 'with :switch callbacks' do
      let(:callback_adapter_class) { stub_const('TagCallbackAdapter', Class.new(Apartment::Adapters::AbstractAdapter)) }

      before { Apartment.adapter = callback_adapter_class.new({}) }
      after { callback_adapter_class.reset_callbacks(:switch) }

      it 'removes the tag when a leave callback raises on release' do
        raising = false
        callback_adapter_class.set_callback(:switch, :before) { raise('callback failed') if raising }
        _result, release = Apartment::Tenant.switch_and_hold('acme') {}
        raising = true

        expect { release.call }.to(raise_error(RuntimeError, 'callback failed'))
        Rails.logger.info('after release')

        expect(line_for('after release')).not_to(include('tenant='))
      end

      it 'pushes no tag when a callback halts the entry' do
        callback_adapter_class.set_callback(:switch, :before) { throw(:abort) }

        expect { Apartment::Tenant.switch_and_hold('acme') {} }.to(raise_error(Apartment::TenantSwitchHalted))
        Rails.logger.info('after halt')

        expect(line_for('after halt')).not_to(include('tenant='))
      end
    end

    # The block form of #tagged, sent through a BroadcastLogger, runs its block
    # once per tagged logger.
    it 'runs the block once when Rails.logger broadcasts to two tagged loggers' do
      second_output = StringIO.new
      Rails.logger = ActiveSupport::BroadcastLogger.new(
        logger, ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(second_output))
      )
      runs = 0

      Apartment::Tenant.switch('acme') do
        runs += 1
        Rails.logger.info('once')
      end

      expect(runs).to(eq(1))
      expect(output.string).to(include('[tenant=acme] once'))
      expect(second_output.string).to(include('[tenant=acme] once'))
    end
  end

  # The elevator holds the tenant until Rack closes the response body, so the
  # tag must last as long: a streamed body logs after the elevator's #call has
  # returned. Each example drives the body the way a server does.
  context 'when the elevator holds the tenant across a streamed body' do
    let(:env) { Rack::MockRequest.env_for('http://acme.example.com/') }

    before do
      Apartment.configure do |config|
        config.tenant_strategy = :schema
        config.default_tenant = 'public'
        config.tenants_provider = -> { %w[acme] }
        config.active_record_log = true
      end
    end

    after { Apartment::Current.reset }

    def call_elevator(body)
      Apartment::Elevators::Generic.new(->(_env) { [200, {}, body] }, ->(_request) { 'acme' }).call(env)
    end

    it 'tags a line logged while Rack iterates the response body' do
      _status, _headers, body = call_elevator(Enumerator.new do |chunks|
        Rails.logger.info('streaming')
        chunks << 'chunk'
      end)

      chunks = body.enum_for(:each).to_a # a Rack server reads a body only through #each
      body.close
      Rails.logger.info('after close')

      expect(chunks).to(eq(['chunk']))
      expect(line_for('streaming')).to(include('[tenant=acme]'))
      expect(line_for('after close')).not_to(include('tenant='))
    end

    it 'removes the tag when Rack closes a body it never iterated' do
      _status, _headers, body = call_elevator(Enumerator.new { |chunks| chunks << 'never read' })
      Rails.logger.info('before close')
      body.close
      Rails.logger.info('after close')

      expect(line_for('before close')).to(include('[tenant=acme]'))
      expect(line_for('after close')).not_to(include('tenant='))
    end

    it 'removes the tag when iterating the body raises and Rack then closes it' do
      _status, _headers, body = call_elevator(Enumerator.new { |_chunks| raise('export failed') })

      expect { body.enum_for(:each).to_a }.to(raise_error(RuntimeError, 'export failed'))
      body.close # a server closes the body even when iterating it raised
      Rails.logger.info('after close')

      expect(line_for('after close')).not_to(include('tenant='))
    end
  end

  context 'when active_record_log is false' do
    before do
      Apartment.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.active_record_log = false
      end
    end

    it 'does not tag log output' do
      Apartment::Tenant.switch('acme') do
        Rails.logger.info('no tag expected')
      end

      expect(output.string).not_to(include('[tenant=acme]'))
      expect(output.string).to(include('no tag expected'))
    end
  end

  context 'when logger does not support tagged' do
    let(:plain_logger) { ActiveSupport::Logger.new(output) }

    before do
      Apartment.configure do |config|
        config.tenant_strategy = :schema
        config.tenants_provider = -> { [] }
        config.active_record_log = true
      end
      Rails.logger = plain_logger
    end

    it 'does not raise and passes through' do
      expect do
        Apartment::Tenant.switch('acme') do
          Rails.logger.info('plain logger')
        end
      end.not_to(raise_error)

      expect(output.string).to(include('plain logger'))
    end
  end
end
