# frozen_string_literal: true

module Rewindly
  module Rails
    # Test annotations and discovery share one fixed process-wide partition.
    # Selecting tests never changes Active Record's connection pool.
    module MinitestSelection
      class << self
        def validate_proxy_configuration!
          config = Rewindly::Rails.configuration
          return unless config.proxy_tests? && !config.enabled?

          raise ConfigurationError,
                "REWINDLY_TEST_MODE=proxy requires Rewindly to be enabled with PostgreSQL or MySQL"
        end

        def prepare(options)
          validate_proxy_configuration!
          return unless Rewindly::Rails.configuration.proxy_tests?

          matches = matching_tests?(options)
          configure_executor(empty: !matches)
          return unless matches

          validate_parallelization!
          Rewindly::Rails.start_daemon
        end

        def matching_tests?(options, all_tests: false)
          discover(all_tests: all_tests) do
            Minitest::Runnable.runnables.any? do |suite|
              next false unless suite <= Minitest::Test

              suite_matches?(suite, options)
            end
          end
        end

        def discovering_all_tests?
          Thread.current[:rewindly_discover_all_tests]
        end

        private

        def suite_matches?(suite, options)
          filter = options[:filter]
          filter = ::Rails::TestUnit::Runner.compose_filter(suite, filter) if defined?(::Rails::TestUnit::Runner)
          filter = normalize_filter(filter)
          exclude = normalize_filter(options[:exclude])

          # Minitest accepts either a method name or Class#method, and
          # Rails' file/line filters implement the same === contract.
          suite.runnable_methods.any? do |method_name|
            names = [method_name, "#{suite}##{method_name}"]
            (!filter || names.any?(filter)) &&
              (!exclude || names.none?(exclude))
          end
        end

        def configure_executor(empty:)
          executor = Minitest.parallel_executor
          return unless executor

          unless executor.singleton_class.ancestors.include?(EmptyPartitionExecutor)
            executor.singleton_class.prepend(EmptyPartitionExecutor)
          end
          executor.instance_variable_set(:@rewindly_empty_partition, empty)
        end

        def discover(all_tests:)
          previous = Thread.current[:rewindly_discover_all_tests]
          Thread.current[:rewindly_discover_all_tests] = all_tests
          yield
        ensure
          Thread.current[:rewindly_discover_all_tests] = previous
        end

        def normalize_filter(filter)
          if filter.is_a?(String) && filter =~ %r{/(.*)/}
            Regexp.new(Regexp.last_match(1))
          else
            filter
          end
        end

        def validate_parallelization!
          executor = Minitest.parallel_executor
          threaded = if executor.respond_to?(:parallelize_with)
                       executor.parallelize_with == :threads && executor.size > 1
                     else
                       Minitest::Runnable.runnables.any? do |suite|
                         suite <= Minitest::Test && suite.test_order == :parallel &&
                           !suite.runnable_methods.empty?
                       end
                     end
          return unless threaded

          raise ConfigurationError,
                "Rewindly proxy tests require process parallelization; thread workers share one test session"
        end
      end

      # Forced Rails parallel workers run their setup even with no queued tests.
      # Skip both lifecycle calls for an empty proxy partition so worker setup
      # cannot create an orphaned worker-owned daemon. Minitest's thread
      # executor also requires start before its normal shutdown can run.
      module EmptyPartitionExecutor
        def start
          super unless @rewindly_empty_partition
        end

        def shutdown
          super unless @rewindly_empty_partition
        end
      end

      module TestClassMethods
        # Without names, mark this class and its descendants. Explicit names
        # mark individual test methods without changing inherited metadata.
        def rewindly(*test_names)
          if test_names.empty?
            @rewindly_all_tests = true
          else
            @rewindly_test_names ||= {}
            test_names.each { |test_name| @rewindly_test_names[test_name.to_s] = true }
          end
        end

        def rewindly_test(description, &block)
          raise ArgumentError, "rewindly_test requires a block" unless block

          test_name = "test_#{description.to_s.gsub(/\s+/, '_')}"
          if respond_to?(:test)
            test(description, &block)
          else
            raise ArgumentError, "#{test_name} is already defined in #{self}" if method_defined?(test_name)

            define_method(test_name, &block)
          end
          rewindly(test_name)
        end

        def rewindly_test?(test_name)
          return true if @rewindly_all_tests
          return true if @rewindly_test_names&.key?(test_name.to_s)

          superclass.respond_to?(:rewindly_test?) && superclass.rewindly_test?(test_name)
        end

        def runnable_methods
          methods = super
          config = Rewindly::Rails.configuration
          return methods unless config.split_tests?
          return methods if MinitestSelection.discovering_all_tests?

          methods.select do |method_name|
            config.include_test?(rewindly: rewindly_test?(method_name))
          end
        end
      end

      module FrameworkMethods
        def plugin_rewindly_selection_init(options)
          MinitestSelection.prepare(options)
        end

        # Minitest 5.27 considers an empty named run a failure. A matching test
        # in the opposite partition is expected, while an unmatched filter
        # should retain the framework's usual failure behavior.
        def empty_run!(options)
          if Rewindly::Rails.configuration.split_tests? &&
             MinitestSelection.matching_tests?(options, all_tests: true)
            return true
          end

          super
        end
      end
    end
  end
end
