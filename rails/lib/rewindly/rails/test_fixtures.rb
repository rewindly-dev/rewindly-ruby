# frozen_string_literal: true

require_relative "minitest_tracking"

module Rewindly
  module Rails
    module FixtureLifecycle
      module TestFixtures
        include MinitestTracking

        private

        def setup_fixtures(config = ActiveRecord::Base)
          return super unless Rewindly::Rails::FixtureLifecycle.enabled?

          if Rewindly::Rails::FixtureLifecycle.loaded?
            @fixture_cache = {}
            @loaded_fixtures = Rewindly::Rails::FixtureLifecycle.loaded_fixtures
            setup_asynchronous_queries_session
            instantiate_fixtures if use_instantiated_fixtures
          else
            super
            Rewindly::Rails::FixtureLifecycle.fixture_loaded!(@loaded_fixtures)
          end

          rewindly_start_tracking
        end

        def teardown_fixtures
          return super unless Rewindly::Rails::FixtureLifecycle.enabled?

          teardown_asynchronous_queries_session
          ActiveRecord::Base.connection_handler.clear_active_connections!(:all)
        end
      end
    end
  end
end
