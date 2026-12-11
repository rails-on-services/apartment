# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'
require 'apartment/concerns/model'

# With force_separate_pinned_pool on PostgreSQL schemas, a pinned model has a
# pool of its own, but SQL that a tenant model generates (a join, a subquery
# built from table_name) runs on the tenant's connection. A bare table name
# resolves there through the tenant's search_path, to the tenant's copy of the
# pinned table (the empty one schema_load_strategy leaves), and the query
# returns the wrong rows with nothing raised. The name is qualified on this
# path too (#525), while the separate pool keeps pinned writes out of a tenant
# transaction, which is what the flag is for.
RSpec.describe('v4 separate pinned pool on PostgreSQL schemas', :integration,
               skip: (if V4_INTEGRATION_AVAILABLE && V4IntegrationHelper.postgresql? &&
                         V4IntegrationHelper.tenant_strategy == :schema
                        false
                      else
                        'requires PostgreSQL schemas'
                      end)) do
  include V4IntegrationHelper

  let(:tmp_dir) { Dir.mktmpdir('apartment_separate_qualify') }
  let(:tenant) { "separate_qualify_#{SecureRandom.hex(4)}" }
  let(:default_schema) { V4IntegrationHelper.default_tenant }

  before do
    V4IntegrationHelper.ensure_test_database!
    config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)
    Apartment.configure do |c|
      c.tenant_strategy = :schema
      c.tenants_provider = -> { [tenant] }
      c.default_tenant = default_schema
      c.check_pending_migrations = false
      c.force_separate_pinned_pool = true
    end
    Apartment.adapter = V4IntegrationHelper.build_adapter(config)
    Apartment.activate!
    Apartment.adapter.create(tenant)

    # The pinned table exists in both schemas, as a schema load leaves it: one
    # row in the default tenant, an empty copy in the tenant.
    default = ActiveRecord::Base.connection
    default.create_table(:separate_accounts, force: true) { |t| t.string(:name) }
    @account_id = default.select_value("INSERT INTO separate_accounts (name) VALUES ('default_row') RETURNING id")
    Apartment::Tenant.switch(tenant) do
      connection = ActiveRecord::Base.connection
      connection.create_table(:separate_accounts, force: true) { |t| t.string(:name) }
      connection.create_table(:separate_posts, force: true) { |t| t.bigint(:separate_account_id) }
      connection.execute("INSERT INTO separate_posts (separate_account_id) VALUES (#{Integer(@account_id)})")
    end

    stub_const('ApplicationRecord', Class.new(ActiveRecord::Base) { self.abstract_class = true })
    stub_const('SeparateAccount', Class.new(ApplicationRecord) do
      self.table_name = 'separate_accounts'
      include Apartment::Model
    end)
    stub_const('SeparatePost', Class.new(ApplicationRecord) do
      self.table_name = 'separate_posts'
      belongs_to :separate_account
    end)
    SeparateAccount.pin_tenant
    Apartment.process_pinned_model(SeparateAccount)
  end

  after do
    ActiveRecord::Base.connection.drop_table(:separate_accounts, if_exists: true)
    V4IntegrationHelper.cleanup_tenants!([tenant], Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    FileUtils.rm_rf(tmp_dir)
  end

  it 'qualifies the pinned table name with the default schema' do
    expect(SeparateAccount.table_name).to(eq("#{default_schema}.separate_accounts"))
  end

  it "joins from a tenant model to the default tenant's table" do
    Apartment::Tenant.switch(tenant) do
      expect(SeparatePost.joins(:separate_account).pluck('separate_accounts.name')).to(eq(['default_row']))
    end
  end

  it "builds subqueries against the default tenant's table" do
    Apartment::Tenant.switch(tenant) do
      expect(SeparatePost.where(separate_account_id: SeparateAccount.select(:id)).count).to(eq(1))
    end
  end

  # Owned by the model itself: any pool other than the tenant's would pass a
  # comparison with SeparatePost's, including the app's default pool.
  it 'still queries the pinned model through its own pool' do
    expect(SeparateAccount.connection_specification_name).to(eq('SeparateAccount'))
    Apartment::Tenant.switch(tenant) do
      expect(SeparateAccount.pluck(:name)).to(eq(['default_row']))
    end
  end

  it 'keeps pinned writes out of a tenant rollback' do
    Apartment::Tenant.switch(tenant) do
      SeparatePost.transaction do
        SeparateAccount.create!(name: 'kept')
        SeparatePost.create!(separate_account_id: @account_id)
        raise(ActiveRecord::Rollback)
      end
    end

    expect(SeparateAccount.where(name: 'kept').count).to(eq(1))
    Apartment::Tenant.switch(tenant) { expect(SeparatePost.count).to(eq(1)) }
  end

  # An abstract pinned base reaches its descendants through table_name_prefix
  # rather than assignment, and the flag also gives it a pool of its own, so this
  # takes both paths at once.
  context 'with an abstract pinned base' do
    before do
      default = ActiveRecord::Base.connection
      default.create_table(:catalog_accounts, force: true) { |t| t.string(:name) }
      catalog_id = default.select_value("INSERT INTO catalog_accounts (name) VALUES ('default_row') RETURNING id")
      Apartment::Tenant.switch(tenant) do
        connection = ActiveRecord::Base.connection
        connection.create_table(:catalog_accounts, force: true) { |t| t.string(:name) }
        connection.create_table(:catalog_posts, force: true) { |t| t.bigint(:catalog_account_id) }
        connection.execute("INSERT INTO catalog_posts (catalog_account_id) VALUES (#{Integer(catalog_id)})")
      end

      stub_const('CatalogRecord', Class.new(ApplicationRecord) do
        self.abstract_class = true
        include Apartment::Model
      end)
      stub_const('CatalogAccount', Class.new(CatalogRecord))
      stub_const('CatalogPost', Class.new(ApplicationRecord) { belongs_to :catalog_account })
      CatalogRecord.pin_tenant
      Apartment.process_pinned_model(CatalogRecord)
    end

    after { ActiveRecord::Base.connection.drop_table(:catalog_accounts, if_exists: true) }

    it "qualifies the descendant, so a tenant model joins to the default tenant's table" do
      expect(CatalogAccount.table_name).to(eq("#{default_schema}.catalog_accounts"))
      Apartment::Tenant.switch(tenant) do
        expect(CatalogPost.joins(:catalog_account).pluck('catalog_accounts.name')).to(eq(['default_row']))
      end
    end

    it "queries the descendant through its base's own pool" do
      expect(CatalogAccount.connection_specification_name).to(eq('CatalogRecord'))
      Apartment::Tenant.switch(tenant) do
        expect(CatalogAccount.pluck(:name)).to(eq(['default_row']))
      end
    end
  end
end
