# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rake'
require 'tmpdir'

# spec_helper.rb deliberately does not load Rails — the gem suite is
# Rails-free (see spec/support/rails_stub.rb). This spec self-requires
# Rails and the Railtie so it actually runs; without that, every example
# silently pended under `bundle exec rspec spec/unit/`. When Rails is
# absent the spec still skips gracefully; RAILTIE_SPEC_REQUIRED turns
# the skip into a hard failure in CI, where the Rails bundle must be
# present. Same idiom as spec/unit/rspec_rails_lifecycle_spec.rb and
# REQUEST_LIFECYCLE_REQUIRED.
railtie_loaded =
  begin
    require('rails')
    require('apartment/railtie')
    true
  rescue LoadError => e
    raise if ENV['RAILTIE_SPEC_REQUIRED']

    warn "[railtie_spec] skipping: #{e.message}"
    false
  end

if railtie_loaded
  RSpec.describe('Apartment::Railtie') do
    describe '.resolve_elevator_class' do
      it 'resolves :subdomain to Apartment::Elevators::Subdomain' do
        klass = Apartment::Railtie.resolve_elevator_class(:subdomain)
        expect(klass).to(eq(Apartment::Elevators::Subdomain))
      end

      it 'resolves :domain to Apartment::Elevators::Domain' do
        klass = Apartment::Railtie.resolve_elevator_class(:domain)
        expect(klass).to(eq(Apartment::Elevators::Domain))
      end

      it 'resolves :host to Apartment::Elevators::Host' do
        klass = Apartment::Railtie.resolve_elevator_class(:host)
        expect(klass).to(eq(Apartment::Elevators::Host))
      end

      it 'raises ConfigurationError for unknown elevator' do
        expect { Apartment::Railtie.resolve_elevator_class(:nonexistent) }
          .to(raise_error(Apartment::ConfigurationError, /Unknown elevator.*nonexistent/))
      end

      it 'includes available elevators in the error message' do
        expect { Apartment::Railtie.resolve_elevator_class(:nonexistent) }
          .to(raise_error(Apartment::ConfigurationError, /subdomain/))
      end

      it 'passes through a class without resolution' do
        klass = Apartment::Railtie.resolve_elevator_class(Apartment::Elevators::Subdomain)
        expect(klass).to(eq(Apartment::Elevators::Subdomain))
      end

      it 'passes through any custom class' do
        custom_class = Class.new(Apartment::Elevators::Generic)
        klass = Apartment::Railtie.resolve_elevator_class(custom_class)
        expect(klass).to(eq(custom_class))
      end

      it 'resolves :header to Apartment::Elevators::Header' do
        klass = Apartment::Railtie.resolve_elevator_class(:header)
        expect(klass).to(eq(Apartment::Elevators::Header))
      end
    end

    describe '.insert_elevator_middleware' do
      let(:middleware_stack) { double('MiddlewareStack') }
      let(:elevator_class) { Apartment::Elevators::Subdomain }

      before do
        Apartment.configure do |config|
          config.tenant_strategy = :schema
          config.tenants_provider = -> { [] }
          config.elevator = :subdomain
        end
      end

      it 'inserts after ActionDispatch::Callbacks' do
        expect(middleware_stack).to(receive(:insert_after).with(ActionDispatch::Callbacks, elevator_class))
        Apartment::Railtie.insert_elevator_middleware(middleware_stack, elevator_class)
      end

      it 'forwards kwargs to insert_after' do
        expect(middleware_stack).to(
          receive(:insert_after).with(ActionDispatch::Callbacks, elevator_class, foo: :bar)
        )
        Apartment::Railtie.insert_elevator_middleware(middleware_stack, elevator_class, foo: :bar)
      end
    end

    describe '.header_trust_warning?' do
      it 'returns true for Header with trusted: false' do
        expect(Apartment::Railtie.header_trust_warning?(Apartment::Elevators::Header, {})).to(be(true))
      end

      it 'returns false for Header with trusted: true' do
        expect(Apartment::Railtie.header_trust_warning?(Apartment::Elevators::Header, { trusted: true })).to(be(false))
      end

      it 'returns true for Header subclass with trusted: false' do
        subclass = Class.new(Apartment::Elevators::Header)
        expect(Apartment::Railtie.header_trust_warning?(subclass, {})).to(be(true))
      end

      it 'returns false for non-Header elevator' do
        expect(Apartment::Railtie.header_trust_warning?(Apartment::Elevators::Subdomain, {})).to(be(false))
      end
    end

    describe '.thread_isolation_warning?' do
      # config.active_support is an OrderedOptions, which answers nil for a setting the app left out.
      let(:app) do
        config = ActiveSupport::OrderedOptions.new
        config.active_support = ActiveSupport::OrderedOptions.new
        Struct.new(:config).new(config)
      end
      let!(:original_level) { ActiveSupport::IsolatedExecutionState.isolation_level }

      after { ActiveSupport::IsolatedExecutionState.isolation_level = original_level }

      it 'is false when the app sets :fiber, although Rails has not applied it yet' do
        ActiveSupport::IsolatedExecutionState.isolation_level = :thread
        app.config.active_support.isolation_level = :fiber

        expect(Apartment::Railtie.thread_isolation_warning?(app)).to(be(false))
      end

      it 'is true when the app sets :thread' do
        ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
        app.config.active_support.isolation_level = :thread

        expect(Apartment::Railtie.thread_isolation_warning?(app)).to(be(true))
      end

      it 'falls back to the current level when the app sets none' do
        ActiveSupport::IsolatedExecutionState.isolation_level = :thread
        expect(Apartment::Railtie.thread_isolation_warning?(app)).to(be(true))

        ActiveSupport::IsolatedExecutionState.isolation_level = :fiber
        expect(Apartment::Railtie.thread_isolation_warning?(app)).to(be(false))
      end
    end

    # Boots a minimal Rails application in a subprocess, so each example runs
    # the Railtie's hooks in Rails' own order in a fresh process. The strings are
    # spliced into boot.rb: requires after the Rails railties, app_config into
    # the Application class, apartment_config into its Apartment.configure
    # block, before_boot ahead of initialize!, and after_boot after it.
    shared_context 'with a Rails application in a subprocess' do
      let(:app_dir) { Dir.mktmpdir('apartment_boot_app') }

      before do
        require('sqlite3')
      rescue LoadError => e
        skip("sqlite3 unavailable in this bundle: #{e.class}")
      end

      after { FileUtils.rm_rf(app_dir) }

      def boot_app(requires: '', app_config: '', apartment_config: '', before_boot: '', after_boot: '')
        File.write(File.join(app_dir, 'boot.rb'), <<~RUBY)
          $LOAD_PATH.unshift(#{File.expand_path('../../lib', __dir__).inspect})
          require 'rails'
          require 'active_record/railtie'
          #{requires}
          require 'apartment'
          require 'apartment/railtie'

          class BootApp < Rails::Application
            config.root = __dir__
            config.eager_load = false
            config.logger = Logger.new(nil)
            #{app_config}
            initializer('apartment.test_config', before: :load_config_initializers) do
              Apartment.configure do |c|
                c.tenant_strategy = :database_name
                c.tenants_provider = -> { [] }
                c.default_tenant = 'default'
                #{apartment_config}
              end
            end
          end

          #{before_boot}
          Rails.application.initialize!
          #{after_boot}
        RUBY
        FileUtils.mkdir_p(File.join(app_dir, 'config'))
        File.write(File.join(app_dir, 'config/database.yml'),
                   { 'test' => { 'adapter' => 'sqlite3', 'database' => 'db/test.sqlite3' } }.to_yaml)
        output, status = Open3.capture2e({ 'RAILS_ENV' => 'test' }, RbConfig.ruby, 'boot.rb', chdir: app_dir)
        raise("boot failed:\n#{output}") unless status.success?

        output
      end
    end

    # The examples above call the predicate directly, so they would still pass
    # if the after_initialize hook read IsolatedExecutionState again. Boot a
    # real Rails application, where Rails applies the configured level only
    # after this Railtie's hook has run.
    describe 'isolation level warning when a Rails application boots' do
      include_context 'with a Rails application in a subprocess'

      def boot(isolation_level)
        boot_app(
          app_config: isolation_level ? "config.active_support.isolation_level = #{isolation_level.inspect}" : '',
          after_boot: <<~'RUBY'
            puts "isolation_level=#{ActiveSupport::IsolatedExecutionState.isolation_level}"
          RUBY
        )
      end

      it 'does not warn in an application that sets :fiber' do
        output = boot(:fiber)

        expect(output).to(include('isolation_level=fiber'))
        expect(output).not_to(include('isolation_level is :thread'))
      end

      it 'warns in an application that sets no isolation level' do
        output = boot(nil)

        expect(output).to(include('isolation_level=thread'))
        expect(output).to(include('[Apartment] WARNING: ActiveSupport isolation_level is :thread'))
      end
    end

    describe '.check_job_companions!' do
      let(:activejob_bundled) { { 'ros-apartment-activejob' => instance_double(Gem::Specification) } }
      let(:sidekiq_bundled) { { 'ros-apartment-sidekiq' => instance_double(Gem::Specification) } }
      let(:activejob_warning) do
        include('ros-apartment-activejob', 'deprecated', 'active_job_tenant_propagation = true').and(match(/remove/i))
      end

      def check(loaded_specs, propagation: false)
        config = Apartment::Config.new
        config.active_job_tenant_propagation = propagation
        Apartment::Railtie.check_job_companions!(config, loaded_specs: loaded_specs)
      end

      context 'when ros-apartment-activejob is required' do
        before { stub_const('Apartment::ActiveJob', Module.new) }

        it 'raises with the setting on, naming the gem and the setting' do
          expect { check(activejob_bundled, propagation: true) }
            .to(raise_error(Apartment::ConfigurationError) do |error|
              expect(error.message).to(include('ros-apartment-activejob', 'active_job_tenant_propagation'))
            end)
        end

        it 'warns with the setting off, without raising' do
          expect { check(activejob_bundled) }.to(output(activejob_warning).to_stderr)
        end
      end

      it 'warns when ros-apartment-activejob is bundled but not required, even with the setting on' do
        expect { check(activejob_bundled, propagation: true) }.to(output(activejob_warning).to_stderr)
      end

      it 'warns when ros-apartment-sidekiq is bundled, naming the generator' do
        expect { check(sidekiq_bundled) }
          .to(output(include('ros-apartment-sidekiq', 'deprecated', 'rails generate apartment:sidekiq')).to_stderr)
      end

      # The original gem and its forks share ros-apartment-sidekiq's constant and
      # payload key, and the generated file refuses to load beside any of them.
      it 'warns when the original apartment-sidekiq is bundled' do
        expect { check({ 'apartment-sidekiq' => instance_double(Gem::Specification) }) }
          .to(output(include('apartment-sidekiq', 'rails generate apartment:sidekiq')).to_stderr)
      end

      it 'warns when a fork under another gem name defines Apartment::Sidekiq' do
        stub_const('Apartment::Sidekiq', Module.new)

        expect { check({}) }.to(output(include('Apartment::Sidekiq', 'rails generate apartment:sidekiq')).to_stderr)
      end

      it 'says nothing when neither companion is bundled' do
        expect { check({}, propagation: true) }.not_to(output.to_stderr)
      end
    end

    # The wiring runs in after_initialize, beside activate!, so only a real boot
    # shows it lands outside the NoDatabaseError rescue and that on_load reaches
    # ActiveJob::Base whenever it loads.
    describe 'job wiring when a Rails application boots' do
      include_context 'with a Rails application in a subprocess'

      let(:report) do
        <<~'RUBY'
          puts "extension=#{ActiveJob::Base.ancestors.count(Apartment::Jobs::ActiveJobExtension)}"
          puts "class_methods=#{ActiveJob::Base.singleton_class.include?(Apartment::Jobs::ActiveJobExtension::ClassMethods)}"
        RUBY
      end

      def boot_with_jobs(propagation, before_boot: '')
        boot_app(requires: "require 'active_job/railtie'",
                 apartment_config: "c.active_job_tenant_propagation = #{propagation}",
                 before_boot: before_boot, after_boot: report)
      end

      it 'leaves ActiveJob::Base alone with the setting off' do
        expect(boot_with_jobs(false)).to(include('extension=0', 'class_methods=false'))
      end

      it 'prepends the extension and its class methods with the setting on' do
        expect(boot_with_jobs(true)).to(include('extension=1', 'class_methods=true'))
      end

      it 'prepends them when the database is missing at boot' do
        output = boot_with_jobs(
          true, before_boot: 'Apartment.define_singleton_method(:activate!) { raise(ActiveRecord::NoDatabaseError) }'
        )

        expect(output).to(include('Database not found', 'extension=1', 'class_methods=true'))
      end
    end

    # End-to-end coverage of the warning path: the predicate's return value is
    # tested above, but those tests would still pass if the middleware
    # initializer stopped calling the predicate or stopped emitting the
    # warning. Run the initializer directly and assert on stderr.
    describe 'apartment.middleware initializer Header trust warning' do
      let(:middleware_stack) { double('MiddlewareStack', insert_after: nil) }
      let(:app) { double('App', middleware: middleware_stack) }
      let(:initializer) { Apartment::Railtie.initializers.find { |i| i.name == 'apartment.middleware' } }

      def configure_with(elevator:, elevator_options: {})
        Apartment.configure do |config|
          config.tenant_strategy = :schema
          config.tenants_provider = -> { [] }
          config.elevator = elevator
          config.elevator_options = elevator_options
        end
      end

      it 'emits the warning for :header without trusted: true' do
        configure_with(elevator: :header)
        expect { initializer.run(app) }.to(output(/Header elevator with trusted: false/).to_stderr)
      end

      it 'does not emit the warning for :header with trusted: true' do
        configure_with(elevator: :header, elevator_options: { trusted: true })
        expect { initializer.run(app) }.not_to(output(/Header elevator/).to_stderr)
      end

      it 'does not emit the warning for a non-Header elevator' do
        configure_with(elevator: :subdomain)
        expect { initializer.run(app) }.not_to(output(/Header elevator/).to_stderr)
      end
    end

    describe '.enhance_migrate_tasks!' do
      let(:migrated) { [] }
      let(:config) { instance_double(Apartment::Config, auto_migrate_tenants: true) }

      around do |example|
        original_app = Rake.application
        Rake.application = Rake::Application.new
        example.run
      ensure
        Rake.application = original_app
      end

      before do
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))
        allow(Apartment).to(receive(:config).and_return(config))
        Rake::Task.define_task('apartment:migrate') { migrated << :tenants }
      end

      # The hook reads the database names from database.yml, as Rails' databases.rake does when it defines
      # db:migrate:NAME: rake_tasks blocks run before ActiveRecord::Base.configurations is loaded.
      def stub_databases(*names)
        databases = names.index_with { |name| { 'adapter' => 'sqlite3', 'database' => "#{name}.sqlite3" } }
        allow(ActiveRecord::Tasks::DatabaseTasks).to(receive(:setup_initial_database_yaml)
          .and_return('test' => databases))
      end

      def define_migrate_tasks(*names)
        names.each { |name| Rake::Task.define_task(name) { migrated << name } }
      end

      # Rails defines db:migrate:NAME only for more than one database.
      it 'hooks db:migrate in a single-database app, whatever the database is named' do
        stub_databases('db_master')
        define_migrate_tasks('db:migrate')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:migrate'].invoke

        expect(migrated).to(eq(['db:migrate', :tenants]))
      end

      # Rails' generated bin/docker-entrypoint and bin/setup call db:prepare, which migrates through
      # DatabaseTasks.prepare_all and never invokes db:migrate.
      it 'hooks db:prepare' do
        stub_databases('db_master')
        define_migrate_tasks('db:migrate', 'db:prepare')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:prepare'].invoke

        expect(migrated).to(eq(['db:prepare', :tenants]))
      end

      it "hooks the primary database's own task, not the others'" do
        stub_databases('primary', 'animals')
        define_migrate_tasks('db:migrate', 'db:migrate:primary', 'db:migrate:animals')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:migrate:animals'].invoke
        Rake::Task['db:migrate:primary'].invoke

        expect(migrated).to(eq(['db:migrate:animals', 'db:migrate:primary', :tenants]))
      end

      it 'takes the first database as the primary when none is named primary' do
        stub_databases('db_master', 'db_audit')
        define_migrate_tasks('db:migrate', 'db:migrate:db_master', 'db:migrate:db_audit')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:migrate:db_audit'].invoke
        Rake::Task['db:migrate:db_master'].invoke

        expect(migrated).to(eq(['db:migrate:db_audit', 'db:migrate:db_master', :tenants]))
      end

      it 'migrates the tenants once when db:migrate and the primary task both run' do
        stub_databases('primary', 'animals')
        define_migrate_tasks('db:migrate', 'db:migrate:primary', 'db:migrate:animals')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:migrate'].invoke
        Rake::Task['db:migrate:primary'].invoke

        expect(migrated.count(:tenants)).to(eq(1))
      end

      # As in a real `rake` run, where load_tasks comes before the active_record.initialize_database initializer
      it 'finds the primary while ActiveRecord::Base.configurations is still empty' do
        stub_databases('primary', 'animals')
        allow(ActiveRecord::Base).to(receive(:configurations).and_return(ActiveRecord::DatabaseConfigurations.new({})))
        define_migrate_tasks('db:migrate:primary')

        Apartment::Railtie.enhance_migrate_tasks!
        Rake::Task['db:migrate:primary'].invoke

        expect(migrated).to(eq(['db:migrate:primary', :tenants]))
      end

      it 'leaves the tenants alone in an app that never configured Apartment' do
        stub_databases('db_master')
        define_migrate_tasks('db:migrate')
        allow(Apartment).to(receive(:config).and_return(nil))

        Apartment::Railtie.enhance_migrate_tasks!

        expect { Rake::Task['db:migrate'].invoke }.not_to(raise_error)
        expect(migrated).to(eq(['db:migrate']))
      end

      it 'hooks nothing that is not defined' do
        stub_databases
        Rake.application.clear

        expect { Apartment::Railtie.enhance_migrate_tasks! }.not_to(raise_error)
        expect(Rake::Task.tasks).to(be_empty)
      end

      # The stub above returns the YAML, so pin that Rails still has the method the hook reads.
      it 'reads a method Rails still defines' do
        expect(ActiveRecord::Tasks::DatabaseTasks).to(respond_to(:setup_initial_database_yaml))
      end

      describe 'opting out' do
        around do |example|
          original = ENV.fetch('APARTMENT_AUTO_MIGRATE_TENANTS', nil)
          example.run
        ensure
          ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = original
        end

        before do
          stub_databases('db_master')
          define_migrate_tasks('db:migrate')
        end

        def migrate_with(env:, config_value: true)
          allow(config).to(receive(:auto_migrate_tenants).and_return(config_value))
          ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = env
          Apartment::Railtie.enhance_migrate_tasks!
          Rake::Task['db:migrate'].invoke
        end

        it 'skips the tenants when config.auto_migrate_tenants is false, and says where that came from' do
          expect { migrate_with(env: nil, config_value: false) }
            .to(output(/db:migrate did not migrate tenants \(config\.auto_migrate_tenants = false\).*apartment:migrate/)
              .to_stdout)
          expect(migrated).to(eq(['db:migrate']))
        end

        it 'lets the environment variable turn the tenant pass off over the config' do
          expect { migrate_with(env: 'false', config_value: true) }
            .to(output(/\(APARTMENT_AUTO_MIGRATE_TENANTS=false\)/).to_stdout)
          expect(migrated).to(eq(['db:migrate']))
        end

        it 'lets the environment variable turn the tenant pass on over the config' do
          migrate_with(env: 'true', config_value: false)
          expect(migrated).to(eq(['db:migrate', :tenants]))
        end

        { ' FALSE ' => false, '0' => false, 'True' => true, '1' => true }.each do |value, runs|
          it "reads #{value.inspect} as #{runs}" do
            expect { migrate_with(env: value, config_value: !runs) }
              .to(output(runs ? '' : /did not migrate tenants/).to_stdout)
            expect(migrated).to(eq(runs ? ['db:migrate', :tenants] : ['db:migrate']))
          end
        end

        it 'defers to the config when the environment variable is empty' do
          expect { migrate_with(env: '  ', config_value: false) }
            .to(output(/config\.auto_migrate_tenants/).to_stdout)
          expect(migrated).to(eq(['db:migrate']))
        end

        # A typo must not let db:migrate migrate the primary and then fail, or silently do what it did not ask
        it 'rejects any other value before db:migrate migrates anything' do
          expect { migrate_with(env: 'no') }
            .to(raise_error(Apartment::ConfigurationError, /APARTMENT_AUTO_MIGRATE_TENANTS.*"no"/))
          expect(migrated).to(be_empty)
        end

        it 'governs db:prepare the same way' do
          define_migrate_tasks('db:prepare')
          ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = 'false'
          Apartment::Railtie.enhance_migrate_tasks!

          expect { Rake::Task['db:prepare'].invoke }
            .to(output(/db:prepare did not migrate tenants \(APARTMENT_AUTO_MIGRATE_TENANTS=false\)/).to_stdout)
          expect(migrated).to(eq(['db:prepare']))
        end

        it 'rejects any other value before db:prepare prepares anything' do
          define_migrate_tasks('db:prepare')
          ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = 'no'
          Apartment::Railtie.enhance_migrate_tasks!

          expect { Rake::Task['db:prepare'].invoke }.to(raise_error(Apartment::ConfigurationError))
          expect(migrated).to(be_empty)
        end

        it 'never stops an explicit apartment:migrate' do
          ENV['APARTMENT_AUTO_MIGRATE_TENANTS'] = 'false'
          Apartment::Railtie.enhance_migrate_tasks!
          Rake::Task['apartment:migrate'].invoke

          expect(migrated).to(eq([:tenants]))
        end
      end

      describe 'VERSION' do
        around do |example|
          original = ENV.fetch('VERSION', nil)
          example.run
        ensure
          ENV['VERSION'] = original
        end

        before do
          stub_databases('db_master')
          define_migrate_tasks('db:migrate', 'db:prepare')
          Apartment::Railtie.enhance_migrate_tasks!
        end

        # Under db:prepare, VERSION runs only the one pending migration it names and never reverts.
        # apartment:migrate VERSION moves the primary and every tenant to that version in either
        # direction, so passing it on could revert what db:prepare left alone.
        ['20260101000000', '0', '1.2.3'].each do |version|
          it "skips the tenants after db:prepare VERSION=#{version}, and says how to migrate them" do
            ENV['VERSION'] = version
            line = "db:prepare did not migrate tenants (VERSION=#{version}). Unset VERSION and run apartment:migrate"
            expect { Rake::Task['db:prepare'].invoke }.to(output(/#{Regexp.escape(line)}/).to_stdout)
            expect(migrated).to(eq(['db:prepare']))
          end
        end

        it 'migrates the tenants after db:prepare with an empty VERSION' do
          ENV['VERSION'] = ''
          Rake::Task['db:prepare'].invoke
          expect(migrated).to(eq(['db:prepare', :tenants]))
        end

        # Rails has just reverted the primary to zero; migrating the tenants would migrate it straight back up
        it 'skips the tenants after VERSION=0, and says so' do
          ENV['VERSION'] = '0'
          expect { Rake::Task['db:migrate'].invoke }
            .to(output(/db:migrate did not migrate tenants \(VERSION=0\)/).to_stdout)
          expect(migrated).to(eq(['db:migrate']))
        end

        ['', '20260101000000'].each do |version|
          it "migrates the tenants after VERSION=#{version.inspect}" do
            ENV['VERSION'] = version
            Rake::Task['db:migrate'].invoke
            expect(migrated).to(eq(['db:migrate', :tenants]))
          end
        end
      end
    end

    # The examples above call enhance_migrate_tasks! on hand-made tasks. These load a real Rails
    # application's tasks in a child process, so they also fail if the rake_tasks block stops calling
    # the hook or runs before Rails defines the migrate tasks. The app migrates a SQLite database whose
    # migration prints a line, and apartment:migrate is replaced with one that prints a line, so the
    # output shows what ran and in which order. The PG job reruns spec/unit with a bundle that has no
    # sqlite3; the unit job, on the sqlite3 gemfiles, runs these.
    describe 'rake db:migrate in a Rails application' do
      let(:app_dir) { Dir.mktmpdir('apartment_tasks_app') }

      before do
        require('sqlite3')
      rescue LoadError => e
        skip("sqlite3 unavailable in this bundle: #{e.class}")
      end

      after { FileUtils.rm_rf(app_dir) }

      def write_app(databases, stub_tenant_migrate: true)
        stub = <<~RUBY
          Rake::Task['apartment:migrate'].clear_actions
          Rake::Task['apartment:migrate'].enhance { puts 'tenants migrated' }
        RUBY
        write_file('Rakefile', <<~RUBY)
          $LOAD_PATH.unshift(#{File.expand_path('../../lib', __dir__).inspect})
          require 'rails'
          require 'active_record/railtie'
          require 'apartment'
          require 'apartment/railtie'

          class TasksApp < Rails::Application
            config.root = __dir__
            config.eager_load = false
            config.logger = Logger.new(nil)
          end

          Rails.application.load_tasks

          #{stub if stub_tenant_migrate}
        RUBY
        write_file('config/environment.rb', 'Rails.application.initialize!')
        write_file('config/initializers/apartment.rb', <<~RUBY)
          Apartment.configure do |config|
            config.tenant_strategy = :database_name
            config.tenants_provider = -> { [] }
            config.default_tenant = 'default'
          end
        RUBY
        configs = databases.transform_values { |db| db.merge('adapter' => 'sqlite3') }
        write_file('config/database.yml', { 'test' => configs }.to_yaml)
        databases.each do |name, db|
          write_file(File.join(db.fetch('migrations_paths', 'db/migrate'), '20260101000000_create_marker.rb'), <<~RUBY)
            class CreateMarker < ActiveRecord::Migration[#{ActiveRecord::Migration.current_version}]
              def up = puts('#{name} migrated')
            end
          RUBY
        end
      end

      def write_file(path, content)
        full_path = File.join(app_dir, path)
        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content)
      end

      def run_rake(*tasks, env: {})
        Open3.capture2e({ 'RAILS_ENV' => 'test' }.merge(env), RbConfig.ruby, Gem.bin_path('rake', 'rake'), *tasks,
                        chdir: app_dir)
      end

      def rake(*tasks, env: {})
        output, status = run_rake(*tasks, env: env)
        raise("rake #{tasks.join(' ')} failed:\n#{output}") unless status.success?

        output.lines.map(&:chomp).grep(/ migrated\z/)
      end

      def write_multi_database_app
        write_app({ 'primary' => { 'database' => 'db/primary.sqlite3' },
                    'animals' => { 'database' => 'db/animals.sqlite3', 'migrations_paths' => 'db/animals_migrate' } })
      end

      it 'migrates the tenants after db:migrate in a single-database app' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } })

        expect(rake('db:migrate')).to(eq(['db_master migrated', 'tenants migrated']))
      end

      it 'migrates the tenants after db:migrate:primary, and not after another database' do
        write_multi_database_app

        expect(rake('db:migrate:animals')).to(eq(['animals migrated']))
        expect(rake('db:migrate:primary')).to(eq(['primary migrated', 'tenants migrated']))
      end

      it 'skips the tenants after db:migrate:primary when APARTMENT_AUTO_MIGRATE_TENANTS is false' do
        write_multi_database_app

        expect(rake('db:migrate:primary', env: { 'APARTMENT_AUTO_MIGRATE_TENANTS' => 'false' }))
          .to(eq(['primary migrated']))
      end

      # The parse runs in a prerequisite, after Rails' own db:load_config has loaded
      # the app and its Apartment.configure, and before the primary's migration.
      it 'rejects a bad APARTMENT_AUTO_MIGRATE_TENANTS before db:migrate:primary migrates anything' do
        write_multi_database_app

        output, status = run_rake('db:migrate:primary', env: { 'APARTMENT_AUTO_MIGRATE_TENANTS' => 'nope' })
        expect(status.success?).to(be(false))
        expect(output).to(include('APARTMENT_AUTO_MIGRATE_TENANTS must be true, false, 1, or 0, got: "nope"'))
        expect(output).not_to(include('primary migrated'))
      end

      # With no schema file, db:prepare creates the database and runs its migrations.
      it 'migrates the tenants after db:prepare migrates the primary' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } })

        expect(rake('db:prepare')).to(eq(['db_master migrated', 'tenants migrated']))
      end

      # With a schema file and no database, db:prepare loads the schema and runs the seeds instead of
      # migrating. The pass still runs, after the seeds, which may have created tenants.
      it 'migrates the tenants after db:prepare loads the schema into a new database' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } })
        rake('db:prepare')
        expect(File).to(exist(File.join(app_dir, 'db/schema.rb')))
        FileUtils.rm_f(File.join(app_dir, 'db/master.sqlite3'))

        expect(rake('db:prepare')).to(eq(['tenants migrated']))
      end

      it 'leaves the tenants alone after db:prepare VERSION=20260101000000, and says so' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } })

        output, status = run_rake('db:prepare', env: { 'VERSION' => '20260101000000' })
        expect(status.success?).to(be(true))
        expect(output).to(include('db_master migrated'))
        expect(output).to(include('db:prepare did not migrate tenants (VERSION=20260101000000)'))
        expect(output).not_to(include('tenants migrated'))
      end

      it 'leaves the tenants alone after db:migrate VERSION=0' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } })
        rake('db:migrate')

        output, status = run_rake('db:migrate', env: { 'VERSION' => '0' })
        expect(status.success?).to(be(true))
        expect(output).to(include('db:migrate did not migrate tenants (VERSION=0)'))
        expect(output).not_to(include('tenants migrated'))
      end

      # The symptom #521 reported, end to end: with the real apartment:migrate, which reads VERSION
      # itself, the primary must still be at zero after the hook has run.
      it 'keeps the primary at zero after db:migrate VERSION=0 with the real apartment:migrate' do
        write_app({ 'db_master' => { 'database' => 'db/master.sqlite3' } }, stub_tenant_migrate: false)
        rake('db:migrate')
        rake('db:migrate', env: { 'VERSION' => '0' })

        output, status = run_rake('db:version')
        expect(status.success?).to(be(true))
        expect(output).to(include('Current version: 0'))
      end
    end

    describe '.deactivate_pool_reaper_in_test_env!' do
      it 'stops Apartment.pool_reaper when Rails.env.test? is true' do
        reaper = instance_double(Apartment::PoolReaper, stop: nil)
        allow(Apartment).to(receive(:pool_reaper).and_return(reaper))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))

        Apartment::Railtie.deactivate_pool_reaper_in_test_env!

        expect(reaper).to(have_received(:stop))
      end

      it 'emits reaper_stopped.apartment with reason :test_env when it stops the reaper' do
        reaper = instance_double(Apartment::PoolReaper, stop: nil)
        allow(Apartment).to(receive(:pool_reaper).and_return(reaper))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))
        events = []
        sub = ActiveSupport::Notifications.subscribe('reaper_stopped.apartment') { |e| events << e }

        Apartment::Railtie.deactivate_pool_reaper_in_test_env!

        expect(events.size).to(eq(1))
        expect(events.first.payload).to(eq(reason: :test_env))
      ensure
        ActiveSupport::Notifications.unsubscribe(sub) if sub
      end

      it 'does nothing outside the test environment' do
        reaper = instance_double(Apartment::PoolReaper, stop: nil)
        allow(Apartment).to(receive(:pool_reaper).and_return(reaper))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('production')))

        Apartment::Railtie.deactivate_pool_reaper_in_test_env!

        expect(reaper).not_to(have_received(:stop))
      end

      it 'is a no-op when no reaper is configured' do
        allow(Apartment).to(receive(:pool_reaper).and_return(nil))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))

        expect { Apartment::Railtie.deactivate_pool_reaper_in_test_env! }.not_to(raise_error)
      end

      it 'leaves the reaper running (and emits no reaper_stopped) when config.reap_in_test is true' do
        reaper = instance_double(Apartment::PoolReaper, stop: nil)
        allow(Apartment).to(receive_messages(pool_reaper: reaper,
                                             config: instance_double(Apartment::Config, reap_in_test: true)))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))
        events = []
        sub = ActiveSupport::Notifications.subscribe('reaper_stopped.apartment') { |e| events << e }

        Apartment::Railtie.deactivate_pool_reaper_in_test_env!

        expect(reaper).not_to(have_received(:stop))
        expect(events).to(be_empty)
      ensure
        ActiveSupport::Notifications.unsubscribe(sub) if sub
      end

      it 'stops the reaper when config.reap_in_test is false' do
        reaper = instance_double(Apartment::PoolReaper, stop: nil)
        allow(Apartment).to(receive_messages(pool_reaper: reaper,
                                             config: instance_double(Apartment::Config, reap_in_test: false)))
        allow(Rails).to(receive(:env).and_return(ActiveSupport::StringInquirer.new('test')))

        Apartment::Railtie.deactivate_pool_reaper_in_test_env!

        expect(reaper).to(have_received(:stop))
      end
    end

    describe 'TenantNotFound rescue_responses mapping' do
      # Unit specs do not boot a Rails::Application, so railtie initializers
      # never run on their own — invoke the initializer block directly with a
      # fake app whose config exposes config.action_dispatch.rescue_responses
      # (the engine config that Rails main's action_dispatch.configure merges
      # in + refreezes during boot).
      let(:fake_app) do
        engine_config = Struct.new(:rescue_responses).new({})
        app_config = Struct.new(:action_dispatch).new(engine_config)
        Struct.new(:config).new(app_config)
      end
      let(:initializer) do
        Apartment::Railtie.initializers.find { |i| i.name == 'apartment.rescue_responses' }
      end

      it 'is registered' do
        expect(initializer).not_to(be_nil)
      end

      it 'contributes to config.action_dispatch.rescue_responses (Rails-main path)' do
        initializer.run(fake_app)
        expect(fake_app.config.action_dispatch.rescue_responses['Apartment::TenantNotFound'])
          .to(eq(:not_found))
      end

      it 'mutates ExceptionWrapper.rescue_responses directly when the hash is mutable (pre-main path)' do
        responses = ActionDispatch::ExceptionWrapper.rescue_responses
        skip 'this Rails freezes the default hash; the direct-mutation path does not apply' if responses.frozen?

        responses.delete('Apartment::TenantNotFound')
        initializer.run(fake_app)
        expect(responses['Apartment::TenantNotFound']).to(eq(:not_found))
      end

      it 'does not raise when ExceptionWrapper.rescue_responses is frozen (Rails-main behavior)' do
        responses = ActionDispatch::ExceptionWrapper.rescue_responses
        previous = responses
        ActionDispatch::ExceptionWrapper.rescue_responses = responses.dup.freeze

        expect { initializer.run(fake_app) }.not_to(raise_error)
      ensure
        ActionDispatch::ExceptionWrapper.rescue_responses = previous
      end
    end

    describe 'apartment.live_tenancy initializer' do
      before do
        require 'action_controller'
        require 'action_controller/metal/live'
        require 'apartment/patches/live_tenant_propagation'
      end

      it 'is registered on the railtie by name' do
        names = Apartment::Railtie.initializers.map(&:name)
        expect(names).to(include('apartment.live_tenancy'))
      end

      it 'prepends Apartment::Patches::LiveTenantPropagation onto ActionController::Live when run' do
        initializer = Apartment::Railtie.initializers.find { |i| i.name == 'apartment.live_tenancy' }
        initializer.run

        expect(ActionController::Live.ancestors).to(include(Apartment::Patches::LiveTenantPropagation))
      end

      it 'is idempotent — re-running does not double-prepend' do
        initializer = Apartment::Railtie.initializers.find { |i| i.name == 'apartment.live_tenancy' }
        initializer.run
        first_count = ActionController::Live.ancestors.count(Apartment::Patches::LiveTenantPropagation)
        initializer.run
        second_count = ActionController::Live.ancestors.count(Apartment::Patches::LiveTenantPropagation)

        expect(second_count).to(eq(first_count))
      end
    end
  end
else
  RSpec.describe('Apartment::Railtie') do
    it('pins the Railtie contract') { skip('requires Rails (run via appraisal or with RAILTIE_SPEC_REQUIRED)') }
  end
end
