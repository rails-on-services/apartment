# frozen_string_literal: true

require 'spec_helper'
require_relative 'support'

# activejob is not a gemspec dependency, so a bundle without it skips this
# file. The integration CI jobs run Rails appraisals and set ACTIVE_JOB_REQUIRED
# so a bundle that lost activejob fails instead of silently covering nothing.
active_job_loaded =
  begin
    require('active_job')
    require_relative('../../support/active_job_support')
    true
  rescue LoadError => e
    raise if ENV['ACTIVE_JOB_REQUIRED']

    warn "[active_job_tenant_propagation_spec] skipping: #{e.message}"
    false
  end

# The unit spec covers the extension's rules with no database. This one covers
# what needs one: a record argument, which Active Job loads by GlobalID inside
# perform_now, and a job Rails enqueues when a transaction commits. The default
# tenant and the job's tenant each hold a widget with id 1 under a different
# name, so a record loaded from the wrong tenant shows up as the wrong name
# instead of raising.
skip_reason = 'requires ActiveRecord, Active Job, and a database gem'
skip_reason = false if V4_INTEGRATION_AVAILABLE && active_job_loaded
RSpec.describe('v4 Active Job tenant propagation', :integration, skip: skip_reason) do
  let(:tmp_dir) { Dir.mktmpdir('apartment_active_job') }
  let(:tenant) { 'job_acme' }
  let(:seen) { [] }
  let(:widget_job) do
    log = seen
    application_job = stub_const('ApplicationJob', Class.new(ActiveJob::Base)) # rubocop:disable Rails/ApplicationJob
    stub_const('WidgetJob', Class.new(application_job) do
      define_method(:perform) { |widget| log << [Apartment::Current.tenant, widget.name] }
    end)
  end

  before(:context) do
    ActiveJobSupport.install!
    GlobalID.app ||= 'apartment-spec'
  end

  before do
    V4IntegrationHelper.ensure_test_database! unless V4IntegrationHelper.sqlite?
    config = V4IntegrationHelper.establish_default_connection!(tmp_dir: tmp_dir)

    stub_const('Widget', Class.new(ActiveRecord::Base) do
      include GlobalID::Identification

      self.table_name = 'widgets'
    end)

    Apartment.configure do |c|
      c.tenant_strategy = V4IntegrationHelper.tenant_strategy
      c.tenants_provider = -> { [tenant] }
      c.default_tenant = V4IntegrationHelper.default_tenant
      c.check_pending_migrations = false
    end
    Apartment.adapter = V4IntegrationHelper.build_adapter(config)
    Apartment.activate!

    V4IntegrationHelper.create_test_table!
    Widget.create!(id: 1, name: 'default widget')
    Apartment.adapter.create(tenant)
    Apartment::Tenant.switch(tenant) do
      V4IntegrationHelper.create_test_table!('widgets', connection: ActiveRecord::Base.connection)
      Widget.create!(id: 1, name: 'acme widget')
    end

    ActiveJobSupport.enqueued_jobs.clear
  end

  after do
    V4IntegrationHelper.cleanup_tenants!([tenant], Apartment.adapter)
    Apartment.clear_config
    Apartment::Current.reset
    if V4IntegrationHelper.sqlite?
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
      FileUtils.rm_rf(tmp_dir)
    end
  end

  # Enqueues a WidgetJob for widget 1 from inside the tenant and returns the
  # payload the test adapter holds for it.
  def enqueue_in_tenant
    Apartment::Tenant.switch(tenant) { widget_job.perform_later(Widget.find(1)) }
    ActiveJobSupport.enqueued_jobs.sole
  end

  it 'loads a record argument from the default tenant for a job created outside any tenant' do
    widget_job.perform_later(Widget.find(1))

    ActiveJob::Base.execute(ActiveJobSupport.enqueued_jobs.sole)

    expect(seen).to(eq([[nil, 'default widget']]))
  end

  # ros-apartment-activejob 1.0.1 failed here: the fresh executor reset the
  # tenant a wrapper had set around execute.
  it "loads a record argument from the job's tenant through execute outside an executor" do
    ActiveJob::Base.execute(enqueue_in_tenant)

    expect(seen).to(eq([[tenant, 'acme widget']]))
  end

  it "loads it through execute inside a backend's executor" do
    payload = enqueue_in_tenant

    ActiveJobSupport.executor.wrap { ActiveJob::Base.execute(payload) }

    expect(seen).to(eq([[tenant, 'acme widget']]))
  end

  # perform_enqueued_jobs without a block: deserialize, then perform_now,
  # which loads the arguments; no execute and no executor.
  it 'loads it when the job is flushed' do
    ActiveJob::Base.deserialize(enqueue_in_tenant).perform_now

    expect(seen).to(eq([[tenant, 'acme widget']]))
  end

  # Rails pushes the job when the transaction commits, after the block that
  # switched into the tenant has exited, so only a tenant captured when the
  # job was created survives.
  it 'runs a job enqueued after commit in the tenant it was created in' do
    after_commit_job = stub_const('AfterCommitWidgetJob', Class.new(widget_job) do
      self.enqueue_after_transaction_commit = true
    end)

    ActiveRecord::Base.transaction do
      Apartment::Tenant.switch(tenant) { after_commit_job.perform_later(Widget.find(1)) }

      expect(ActiveJobSupport.enqueued_jobs).to(be_empty)
    end
    ActiveJob::Base.execute(ActiveJobSupport.enqueued_jobs.sole)

    expect(seen).to(eq([[tenant, 'acme widget']]))
  end
end
