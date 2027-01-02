# frozen_string_literal: true

module Apartment
  # Writes the Sidekiq middleware into the app, which owns it from then on.
  # Core never loads Sidekiq; see docs/designs/job-tenant-propagation.md.
  class SidekiqGenerator < Rails::Generators::Base
    source_root File.expand_path('templates', __dir__)

    def copy_initializer
      template('apartment_sidekiq.rb', File.join('config', 'initializers', 'apartment_sidekiq.rb'))
    end

    def show_follow_up
      companion = Apartment::Jobs.sidekiq_companion
      if companion
        say("Remove #{companion} from your Gemfile in this same deploy: " \
            'config/initializers/apartment_sidekiq.rb raises while it is loaded, ' \
            'because both would switch every job.')
      end
      say('config/initializers/apartment_sidekiq.rb is yours to edit. To apply a later version of ' \
          'the template, re-run `rails generate apartment:sidekiq`; it asks before overwriting your changes.')
    end
  end
end
