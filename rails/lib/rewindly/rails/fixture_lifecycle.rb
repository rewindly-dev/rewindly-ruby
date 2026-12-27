# frozen_string_literal: true

require_relative "fixture_baseline"
require_relative "fixture_dependencies"
require_relative "fixture_restore"
require_relative "fixture_table_names"
require_relative "fixture_upsert"
require_relative "test_fixtures"

module Rewindly
  module Rails
    # Keeps a worker-local fixture baseline when Rewindly replaces Rails'
    # transactional test isolation. Rails otherwise reloads every fixture for
    # every test when use_transactional_tests is false.
    module FixtureLifecycle
      extend FixtureBaseline
      extend FixtureDependencies
      extend FixtureRestore
      extend FixtureTableNames
      extend FixtureUpsert

      # Rails expands associations while building rows. Repeating table_rows
      # after insertion can lose generated join tables.
      module LoadedTableNames
        attr_reader :rewindly_table_names

        def table_rows
          super.tap { |rows| @rewindly_table_names = rows.keys unless rewindly_table_names }
        end
      end

      class << self
        attr_reader :fixture_tables, :baseline_tables, :loaded_fixtures

        def enabled?(test_case = nil)
          !Rewindly::Rails.configuration.direct_tests? &&
            Rewindly::Rails.configuration.preload_fixtures &&
            !Rewindly::Rails.configuration.passthrough &&
            applicable?(test_case)
        end

        def applicable?(test_case = nil)
          test_case ||= ActiveSupport::TestCase if defined?(ActiveSupport::TestCase)
          test_case.respond_to?(:fixture_table_names) && defined?(ActiveRecord::FixtureSet)
        end

        def defer_table_discovery!
          ActiveRecord::FixtureSet.prepend(LoadedTableNames) unless ActiveRecord::FixtureSet < LoadedTableNames
          @defer_table_discovery = true
        end

        def prepare!(test_case = ActiveSupport::TestCase)
          return unless enabled?
          return if @prepared

          fixture_sets = build_fixture_sets(test_case)
          @fixture_tables = fixture_sets
                            .flat_map { |fixture_set| fixture_set.table_rows.keys }
                            .map { |table| normalize_table(table) }
                            .uniq
                            .sort
                            .freeze
          add_fixture_tables_to_exceptions!
          @baseline_tables = cached_exception_tables.freeze
          @prepared = true
        end

        def setup_deferred?
          enabled?
        end

        def fixture_loaded!(fixtures)
          options = @defer_table_discovery ? register_fixture_tables(fixture_table_names(fixtures)) : {}
          capture_baseline!
          Rewindly::Rails.setup_completed(**options)
          @loaded_fixtures = fixtures
        end

        def restore_tables(result)
          tables = result.fetch(:restore_tables)
          @restore_all_dependents = result.fetch(:restore_all_dependents)
          return tables if tables.is_a?(Array) && tables.empty?

          Array(tables).map { |table| normalize_table(table) }.uniq
        end

        def restore!(restore_tables)
          return if restore_tables.empty?

          tables = restoration_tables(restore_tables)
          return if tables.empty?

          benchmark_start = Process.clock_gettime(Process::CLOCK_MONOTONIC) if ENV.key?("REWINDLY_BENCH")
          connection = ActiveRecord::Base.connection
          ordered_tables = referentially_ordered_tables(tables)
          statements = (ordered_tables || tables).filter_map { |table| upsert_baseline_sql(connection, table) }
          if statements.empty?
            benchmark_start = nil
            return
          end

          execute_restore(connection, tables, statements, disable_checks: ordered_tables.nil?)
        ensure
          record_restore_time(benchmark_start) if benchmark_start
        end

        def reset!
          report_restore_timings
          @defer_table_discovery = false
          @prepared = false
          @fixture_tables = nil
          @baseline_tables = nil
          @baseline_positions = nil
          @table_aliases = nil
          @loaded_fixtures = nil
          @rspec_key = nil
          @baseline_rows = nil
          @baseline_upsert_sql = nil
          @primary_keys = nil
          @dependent_tables = nil
          @mutating_dependent_tables = nil
          @restore_all_dependents = nil
        end

        private

        def record_restore_time(benchmark_start)
          @restore_bench_count = (@restore_bench_count || 0) + 1
          @restore_bench_seconds = (@restore_bench_seconds || 0.0) +
                                   Process.clock_gettime(Process::CLOCK_MONOTONIC) - benchmark_start
        end

        def report_restore_timings
          return unless @restore_bench_count

          warn format("[rewindly-bench] Rails fixture restore pid=%<pid>d calls=%<calls>d total_ms=%<ms>.2f",
                      pid: Process.pid, calls: @restore_bench_count, ms: @restore_bench_seconds * 1000)
          @restore_bench_count = @restore_bench_seconds = nil
        end
      end
    end
  end
end
