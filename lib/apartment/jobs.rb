# frozen_string_literal: true

module Apartment
  # Tenant propagation into background jobs. See
  # docs/designs/job-tenant-propagation.md.
  module Jobs
    SIDEKIQ_COMPANION_GEMS = %w[ros-apartment-sidekiq apartment-sidekiq].freeze
    private_constant :SIDEKIQ_COMPANION_GEMS

    # Names the Sidekiq companion this app has, or nil: ros-apartment-sidekiq,
    # the original apartment-sidekiq, or a fork published under another name,
    # which only the constant they all define gives away. One definition, so the
    # boot check and the generator agree with the generated file, which raises on
    # the constant. The gem names also find one declared require: false.
    #
    # @api private
    def self.sidekiq_companion(loaded_specs = Gem.loaded_specs)
      SIDEKIQ_COMPANION_GEMS.find { |name| loaded_specs.key?(name) } ||
        ('the gem that defines Apartment::Sidekiq' if defined?(::Apartment::Sidekiq))
    end
  end
end
