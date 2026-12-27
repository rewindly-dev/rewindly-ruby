# frozen_string_literal: true

module Rewindly
  module Rails
    module TestLifecycle
      # Sets up the session and executes the provided block for seed data.
      # This must be called before running tests.
      #
      # @example Basic usage with seed data
      #   Rewindly::Rails.setup do
      #     SeedDo.seed!
      #   end
      #
      # @example In parallel tests (test/test_helper.rb)
      #   parallelize_setup do |worker|
      #     Rewindly::Rails.setup do
      #       SeedDo.seed!
      #     end
      #   end
      #
      # @yield Block containing seed data setup code
      # @return [void]
      # @raise [Rewindly::SessionError] if setup fails
      def setup
        if configuration.enabled?
          start unless @session
          reconnect_active_record

          # Execute the setup block (seed data, etc.)
          yield if block_given?

          # Passthrough sessions do not track tables or perform cleanup, so
          # building a PK cache cannot affect their behavior.
          setup_completed unless configuration.passthrough || FixtureLifecycle.setup_deferred?
        elsif block_given?
          # When disabled, just run the setup block for seeding
          yield
        end
      end

      # Framework hooks also complete setup after the first fixture load.
      # Remember the session so ordinary tests add no extra lifecycle calls.
      def setup_completed(**options)
        return unless @session
        return if configuration.passthrough

        @session.setup_completed(**options)
        @setup_completed_session = @session
      end

      # Validates that transactional tests are disabled
      # Rewindly handles test isolation by tracking and cleaning up modified tables,
      # which conflicts with Rails' transactional tests mechanism.
      #
      # In passthrough mode, SQL tracking is disabled, so transactional tests
      # can be used for cleanup instead.
      #
      # @param framework [Symbol] :rspec or :minitest
      # @raise [ConfigurationError] if transactional tests are enabled (unless passthrough mode)
      def validate_transactional_tests!(framework)
        # Skip validation in passthrough mode (SQL tracking disabled)
        return if configuration.passthrough

        transactional_enabled = case framework
                                when :rspec
                                  defined?(RSpec) && RSpec.configuration.respond_to?(:use_transactional_fixtures) &&
                                  RSpec.configuration.use_transactional_fixtures
                                when :minitest
                                  defined?(ActiveSupport::TestCase) && ActiveSupport::TestCase.use_transactional_tests
                                else
                                  false
                                end

        return unless transactional_enabled

        raise ConfigurationError, <<~MESSAGE
          use_transactional_tests (or use_transactional_fixtures) must be disabled when using Rewindly.

          Rewindly handles test isolation by tracking and cleaning up modified tables,
          which conflicts with Rails' transactional tests mechanism.

          Add this to your test configuration:

            #{framework == :rspec ? 'config.use_transactional_fixtures = false' : 'self.use_transactional_tests = false'}

        MESSAGE
      end

      # Starts tracking for a test
      def start_test(test_name)
        return unless @session
        return if configuration.passthrough

        # Plain tests may have no fixture hook to finish deferred setup.
        setup_completed unless @setup_completed_session.equal?(@session)
        start_with_reconnect(test_name)
      end

      # Ends the current test, performs cleanup, and returns restoration metadata.
      def end_test
        return unless @session
        return if configuration.passthrough

        @session.end_test
      end

      # Returns the proxy port for database connections
      def proxy_port
        @session&.proxy_port
      end

      private

      def start_with_reconnect(test_name)
        @session.start_test(test_name)
      rescue Rewindly::SessionError => e
        # The start endpoint already validates that the proxy has a live DB
        # connection. Avoid two status polls on every healthy test and recover
        # only when the endpoint reports a failed precondition.
        raise unless e.respond_to?(:status) && e.status == 412

        reconnect_active_record
        @session.start_test(test_name)
      end
    end
    private_constant :TestLifecycle
  end
end
