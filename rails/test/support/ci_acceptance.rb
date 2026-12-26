# frozen_string_literal: true

require "json"
require "minitest"

module RewindlyCI
  module AcceptanceGuard
    MINIMUM_TESTS = 4

    class Reporter < Minitest::StatisticsReporter
      def initialize(io, options, expected_tests:, summary_path:)
        super(io, options)
        @expected_tests = expected_tests
        @summary_path = summary_path
      end

      def passed?
        super && @expected_tests >= MINIMUM_TESTS && count == @expected_tests && skips.to_i.zero?
      end

      def report
        super
        summary = {
          expected_tests: @expected_tests,
          tests: count,
          assertions: assertions,
          failures: failures,
          errors: errors,
          skips: skips,
          success: passed?
        }
        temporary_path = "#{@summary_path}.tmp"
        File.write(temporary_path, JSON.pretty_generate(summary))
        File.rename(temporary_path, @summary_path)
        return if passed?

        io.puts "Acceptance CI requires all #{@expected_tests} tests without skips (ran #{count}, skipped #{skips})."
      end
    end

    def self.install!
      return unless ENV["REWINDLY_RAILS_ACCEPTANCE_STRICT"] == "1"
      return if Minitest.extensions.include?("rewindly_ci_acceptance")

      Minitest.extensions << "rewindly_ci_acceptance"
      Minitest.define_singleton_method(:plugin_rewindly_ci_acceptance_init) do |options|
        suites = Minitest::Runnable.runnables.select do |test_class|
          test_class.name&.end_with?("AcceptanceTest")
        end
        expected_tests = suites.sum { |test_class| test_class.runnable_methods.length }
        directory = ENV.fetch("REWINDLY_RAILS_ACCEPTANCE_LOG_DIR")
        reporter << RewindlyCI::AcceptanceGuard::Reporter.new(
          options[:io], options,
          expected_tests: expected_tests,
          summary_path: File.join(directory, "summary.json")
        )
      end
    end
  end
end

RewindlyCI::AcceptanceGuard.install!
