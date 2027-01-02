# frozen_string_literal: true

require_relative "minitest_tracking"

module Rewindly
  module Rails
    module FixtureLifecycle
      module TestFixtures
        include MinitestTracking

        private

        def setup_fixtures(config = ActiveRecord::Base)
          super
          return unless FixtureLifecycle.enabled?

          FixtureLifecycle.fixture_loaded!(@loaded_fixtures) unless FixtureLifecycle.loaded?
          rewindly_start_tracking
        end

        # Let each Rails version manage its own setup and teardown, including
        # asynchronous query sessions. Only reuse the database load.
        def load_fixtures(config)
          return super unless FixtureLifecycle.enabled? && FixtureLifecycle.loaded?

          FixtureLifecycle.loaded_fixtures
        end
      end
    end
  end
end
