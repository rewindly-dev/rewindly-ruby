# frozen_string_literal: true

require "rewindly"
require "rewindly/rails"

return unless defined?(Minitest)

require_relative "minitest_selection"

Minitest.singleton_class.prepend(Rewindly::Rails::MinitestSelection::FrameworkMethods)
Minitest.extensions << "rewindly_selection"
Minitest::Test.singleton_class.prepend(Rewindly::Rails::MinitestSelection::TestClassMethods) if defined?(Minitest::Test)
Rewindly::Rails::MinitestSelection.validate_proxy_configuration!

if Rewindly::Rails.configuration.enabled? && !Rewindly::Rails.configuration.split_tests?
  # Start the suite-wide daemon in the parent before Rails forks process
  # workers. Workers create and close only their own database sessions.
  Rewindly::Rails.start_daemon
end

Minitest.after_run do
  Rewindly::Rails.stop if Rewindly::Rails.configuration.enabled? &&
                          (Rewindly::Rails.daemon || Rewindly::Rails.session)
end

module Rewindly
  module Rails
    module MinitestFixtureHooks
      private

      def setup_fixtures(*)
        super
        return unless Rewindly::Rails.configuration.proxy_tests?
        return unless Rewindly::Rails.configuration.enabled? && Rewindly::Rails.session
        return if @rewindly_test_started

        # Active Support runs user setup callbacks before before_setup returns.
        # Start at the fixture boundary so those writes are tracked too.
        rewindly_start_tracking
      end
    end

    module MinitestHooks
      include MinitestTracking

      def before_setup
        # This module is also inherited through Minitest::Test. Only the
        # outermost Rails hook should own the fixture/tracking boundary.
        return super if @rewindly_before_setup_active || rewindly_nested_plain_test?

        @rewindly_before_setup_active = true
        begin
          config = Rewindly::Rails.configuration
          rewindly_configure_isolation(config)

          rewindly_connect_before_fixtures(config)

          super
          return unless config.enabled? && Rewindly::Rails.session
          return if @rewindly_test_started

          Rewindly::Rails::FixtureLifecycle.prepare_plain_test!
          rewindly_start_tracking
        ensure
          @rewindly_before_setup_active = false
        end
      end

      def after_teardown
        return super if @rewindly_after_teardown_active

        @rewindly_after_teardown_active = true
        begin
          # Teardown callbacks and fixture teardown stay inside the tracking
          # boundary, even if teardown raises or fixtures aren't cached.
          super
        ensure
          @rewindly_after_teardown_active = false
          if @rewindly_test_started
            result = rewindly_end_tracking
            if Rewindly::Rails::FixtureLifecycle.enabled?
              restore_tables = Rewindly::Rails::FixtureLifecycle.restore_tables(result)
              Rewindly::Rails::FixtureLifecycle.restore!(restore_tables)
            end
          end
        end
      end

      private

      def rewindly_connect_before_fixtures(config)
        # Initialize Rewindly before super loads fixtures through the proxy.
        return unless config.enabled? && !Rewindly::Rails.session

        Rewindly::Rails.validate_transactional_tests!(:minitest) unless config.proxy_tests?
        Rewindly::Rails.start
        Rewindly::Rails.reconnect_active_record
      end

      def rewindly_validate_preloading(config)
        return unless config.enabled? && config.preload_fixtures && !config.passthrough
        return if Rewindly::Rails::FixtureLifecycle.applicable?

        raise ConfigurationError,
              "preload_fixtures requires Rails fixture support. Load rails/test_help before rewindly/rails/minitest."
      end

      def rewindly_configure_isolation(config)
        Rewindly::Rails::MinitestSelection.validate_proxy_configuration!
        rewindly_validate_preloading(config)
        return unless config.proxy_tests? && !config.passthrough

        # Disable Rails isolation before fixture setup, including explicit
        # per-database transaction opt-ins.
        self.use_transactional_tests = false if respond_to?(:use_transactional_tests=)
        self.database_transactions_config = {} if respond_to?(:database_transactions_config=)
      end
    end
  end
end

Minitest::Test.prepend(Rewindly::Rails::MinitestHooks) if defined?(Minitest::Test)

if defined?(ActiveSupport::TestCase)
  ActiveSupport::TestCase.prepend(Rewindly::Rails::FixtureLifecycle::TestFixtures)
  ActiveSupport::TestCase.prepend(Rewindly::Rails::MinitestFixtureHooks)
  ActiveSupport::TestCase.prepend(Rewindly::Rails::MinitestHooks)

  # Setup parallelize hooks if parallelize is available
  if ActiveSupport::TestCase.respond_to?(:parallelize_setup)
    ActiveSupport::TestCase.parallelize_setup do |worker|
      Rewindly::Rails.configuration.worker_id = worker
    end

    ActiveSupport::TestCase.parallelize_teardown do |_worker|
      Rewindly::Rails.stop_session if Rewindly::Rails.configuration.enabled? && Rewindly::Rails.session
    end
  end
end
