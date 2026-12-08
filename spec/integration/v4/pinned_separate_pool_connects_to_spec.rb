# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'
require 'apartment/concerns/model'

# On the separate-pool path, a pinned model's :writing pool must come from the
# connection it inherits, as every other role's does. Built from the adapter's
# base config instead, a model whose base class connects_to another database
# read and wrote the app's primary, which is the shape the README recommends
# pinning. SQLite takes this path by default and gives the spec a real second
# database for the price of a file; connects_to is emulated with one
# establish_connection on the base class, which is what it does per role.
RSpec.describe('v4 separate pinned pool under a base that connects_to another database', :integration,
               skip: (V4_INTEGRATION_AVAILABLE && V4IntegrationHelper.sqlite? ? false : 'requires SQLite')) do
  include V4IntegrationHelper

  let(:tmp_dir) { Dir.mktmpdir('apartment_pinned_connects_to') }
  let(:tenant) { "pinned_connects_to_#{SecureRandom.hex(4)}" }
  let(:other_config) { { 'adapter' => 'sqlite3', 'database' => File.join(tmp_dir, 'other.sqlite3') } }

  before do
    V4IntegrationHelper.ensure_test_database!
    config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)

    Apartment.configure do |c|
      c.tenant_strategy = V4IntegrationHelper.tenant_strategy
      c.tenants_provider = -> { [tenant] }
      c.default_tenant = V4IntegrationHelper.default_tenant
      c.check_pending_migrations = false
    end
    Apartment.adapter = V4IntegrationHelper.build_adapter(config)
    Apartment.activate!
    Apartment.adapter.create(tenant)

    # The same table in the primary, so a pool pointed at the wrong database reads a row instead of raising
    ActiveRecord::Base.connection.create_table(:other_settings, force: true) { |t| t.string(:label) }
    ActiveRecord::Base.connection.execute("INSERT INTO other_settings (label) VALUES ('primary_row')")

    stub_const('OtherRecord', Class.new(ActiveRecord::Base) { self.abstract_class = true })
    ActiveRecord::Base.connected_to(role: ActiveRecord.writing_role) { OtherRecord.establish_connection(other_config) }
    OtherRecord.connection.create_table(:other_settings, force: true) { |t| t.string(:label) }
    OtherRecord.connection.execute("INSERT INTO other_settings (label) VALUES ('other_row')")
  end

  after do
    %w[OtherRecord OtherSetting].each { |name| ActiveRecord::Base.connection_handler.remove_connection_pool(name) }
    ActiveRecord::Base.connection.drop_table(:other_settings, if_exists: true)
    V4IntegrationHelper.cleanup_tenants!([tenant], Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    FileUtils.rm_rf(tmp_dir)
  end

  def writing_pool_for(klass)
    ActiveRecord::Base.connection_handler.retrieve_connection_pool(
      klass.connection_specification_name, role: ActiveRecord.writing_role
    )
  end

  context 'when a model under the base is pinned' do
    before do
      stub_const('OtherSetting', Class.new(OtherRecord) do
        self.table_name = 'other_settings'
        include Apartment::Model
      end)
      OtherSetting.pin_tenant
      Apartment.process_pinned_model(OtherSetting)
    end

    it "reads the base's database, inside a tenant and out" do
      expect(OtherSetting.pluck(:label)).to(eq(['other_row']))
      Apartment::Tenant.switch(tenant) { expect(OtherSetting.pluck(:label)).to(eq(['other_row'])) }
    end

    it "keeps the base's database config on its own pool" do
      expect(OtherSetting.connection_specification_name).to(eq('OtherSetting'))
      expect(writing_pool_for(OtherSetting).db_config.database).to(eq(other_config['database']))
    end
  end

  context 'when the base itself is pinned' do
    before do
      OtherRecord.include(Apartment::Model)
      OtherRecord.pin_tenant
      Apartment.process_pinned_model(OtherRecord)
      stub_const('OtherSetting', Class.new(OtherRecord) { self.table_name = 'other_settings' })
    end

    it "reads the base's database through its subclasses" do
      Apartment::Tenant.switch(tenant) { expect(OtherSetting.pluck(:label)).to(eq(['other_row'])) }
    end
  end
end
