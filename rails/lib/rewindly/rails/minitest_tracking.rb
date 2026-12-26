# frozen_string_literal: true

module Rewindly
  module Rails
    # Fixture setup and ordinary Minitest setup can both start tracking.
    # Only the instance that started it may end it.
    module MinitestTracking
      SESSION_KEY = :rewindly_minitest_session
      private_constant :SESSION_KEY

      private

      def rewindly_start_tracking
        return if Rewindly::Rails.configuration.passthrough

        Rewindly::Rails.start_test(name)
        @rewindly_test_started = true
        Thread.current.thread_variable_set(SESSION_KEY, Rewindly::Rails.session)
      end

      def rewindly_nested_plain_test?
        return false if defined?(ActiveSupport::TestCase) && is_a?(ActiveSupport::TestCase)

        session = Thread.current.thread_variable_get(SESSION_KEY)
        session&.equal?(Rewindly::Rails.session)
      end

      def rewindly_end_tracking
        @rewindly_test_started = false
        Thread.current.thread_variable_set(SESSION_KEY, nil)
        Rewindly::Rails.end_test
      end
    end
  end
end
