# frozen_string_literal: true

require "rewindly"
require "rewindly/rails"

return unless defined?(RSpec)

module Rewindly
  module Rails
    # RSpec inclusion filters use OR, and explicit example/line/id selectors
    # bypass exclusions. Apply the process partition after RSpec's own filters
    # so those selectors can only narrow it. Filtering here also sees metadata
    # derived by callbacks registered after this integration was loaded.
    module RSpecSelection
      def prune(examples)
        selected = super
        configuration = Rewindly::Rails.configuration
        return selected unless configuration.split_tests?

        @rewindly_native_matches ||= {}.compare_by_identity
        @rewindly_native_matches[examples] = selected.any?

        selected.select do |example|
          configuration.include_test?(rewindly: !!example.metadata[:rewindly])
        end
      end

      def rewindly_native_matches?(examples)
        @rewindly_native_matches && @rewindly_native_matches[examples]
      end
    end

    # An empty partition is successful when the native filters selected
    # examples for the other process. Keep genuinely unmatched filters failing.
    # Wrap the runner because RSpec skips suite hooks during a dry run.
    module RSpecPartitionRunner
      def run_specs(example_groups)
        return super unless Rewindly::Rails.configuration.split_tests?
        return super unless @configuration.fail_if_no_examples && @world.example_count(example_groups).zero?

        native_matches = @world.filtered_examples.keys.any? do |group|
          @configuration.filter_manager.rewindly_native_matches?(group.examples)
        end
        return super unless native_matches

        original = @configuration.fail_if_no_examples
        @configuration.fail_if_no_examples = false
        begin
          super
        ensure
          @configuration.fail_if_no_examples = original
        end
      end
    end

    # Resolve fixtures before tracking starts. Let rspec-rails run its normal
    # setup and teardown, substituting only the result of the database load.
    module RSpecFixtures
      def rewindly_preload_fixtures
        paths = respond_to?(:fixture_paths) ? fixture_paths : [fixture_path]
        key = [fixture_table_names.dup, paths.dup, fixture_class_names.dup]
        @rewindly_fixtures = FixtureLifecycle.preload_rspec!(key) { load_fixtures(ActiveRecord::Base) }
      end

      private

      def load_fixtures(config)
        @rewindly_fixtures || super
      end
    end

    module RSpecLifecycle
      module_function

      def tracking_enabled?
        configuration = Rewindly::Rails.configuration
        return false if configuration.direct_tests? || RSpec.world.example_count.zero?

        if configuration.proxy_tests? && !configuration.enabled?
          raise Rewindly::Rails::ConfigurationError,
                "REWINDLY_TEST_MODE=proxy requires Rewindly to be enabled for the test database."
        end
        return false unless configuration.enabled?

        Rewindly::Rails.validate_transactional_tests!(:rspec)

        validate_groups! unless configuration.passthrough
        true
      end

      def validate_groups!
        # rspec-rails copies this setting into example groups when they are
        # defined. Also reject a group override rather than changing it after
        # fixture support has already been configured.
        RSpec.world.example_groups.flat_map(&:descendants).each do |group|
          next if group.filtered_examples.empty?
          next unless group.respond_to?(:use_transactional_tests) && group.use_transactional_tests

          raise Rewindly::Rails::ConfigurationError,
                "use_transactional_tests must be disabled for Rewindly example groups. " \
                "Set config.use_transactional_fixtures = Rewindly::Rails.transactional_tests? before defining examples."
        end
      end

      def run_example(example, instance)
        return example.run unless Rewindly::Rails.configuration.enabled? && Rewindly::Rails.session

        preload = FixtureLifecycle.enabled?(instance.class) && instance.is_a?(ActiveRecord::TestFixtures)
        instance.extend(RSpecFixtures).rewindly_preload_fixtures if preload
        Rewindly::Rails.start_test(example.full_description)
        begin
          example.run
        ensure
          result = Rewindly::Rails.end_test
          FixtureLifecycle.restore!(FixtureLifecycle.restore_tables(result)) if preload
        end
      end
    end
  end
end

RSpec::Core::FilterManager.prepend(Rewindly::Rails::RSpecSelection)
RSpec::Core::Runner.prepend(Rewindly::Rails::RSpecPartitionRunner)

RSpec.configure do |config|
  lifecycle = Rewindly::Rails::RSpecLifecycle

  config.prepend_before(:suite) do
    next unless lifecycle.tracking_enabled?

    Rewindly::Rails.start

    # This process uses the proxy pool for its entire suite.
    Rewindly::Rails.reconnect_active_record
  end

  config.append_after(:suite) do
    # Helpers can start Rewindly before the suite or in an empty partition.
    if Rewindly::Rails.daemon && !Rewindly::Rails.owns_daemon?
      Rewindly::Rails.stop_session if Rewindly::Rails.session
    elsif Rewindly::Rails.session || Rewindly::Rails.owns_daemon?
      Rewindly::Rails.stop
    end
  end

  config.around(:each) do |example|
    lifecycle.run_example(example, self)
  end
end
