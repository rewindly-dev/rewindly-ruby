# frozen_string_literal: true

module Rewindly
  module Rails
    # Keeps a worker-local fixture baseline when Rewindly replaces Rails'
    # transactional test isolation. Rails otherwise reloads every fixture for
    # every test when use_transactional_tests is false.
    module FixtureLifecycle
      POSTGRES_COMPARABLE_TYPES = [
        "bigint", "boolean", "bytea", "character", "character varying", "date",
        "double precision", "integer", "interval", "jsonb", "numeric", "real",
        "smallint", "text", "time without time zone", "time with time zone",
        "timestamp without time zone", "timestamp with time zone", "uuid"
      ].freeze
      private_constant :POSTGRES_COMPARABLE_TYPES

      class << self
        attr_reader :fixture_tables, :baseline_tables, :loaded_fixtures

        def enabled?
          !Rewindly::Rails.configuration.direct_tests? &&
            Rewindly::Rails.configuration.preload_fixtures &&
            !Rewindly::Rails.configuration.passthrough &&
            applicable?
        end

        def applicable?
          defined?(ActiveSupport::TestCase) &&
            ActiveSupport::TestCase.respond_to?(:fixture_table_names) &&
            defined?(ActiveRecord::FixtureSet)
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

        def loaded?
          !@loaded_fixtures.nil?
        end

        def fixture_loaded!(fixtures)
          @loaded_fixtures = fixtures
          capture_baseline!
          Rewindly::Rails.setup_completed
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

          if connection.adapter_name.downcase.match?(/postgres/)
            restore_postgresql(connection, tables, statements, disable_triggers: ordered_tables.nil?)
          else
            restore_mysql(connection, statements, disable_checks: ordered_tables.nil?)
          end
        ensure
          if benchmark_start
            @restore_bench_count = (@restore_bench_count || 0) + 1
            @restore_bench_seconds = (@restore_bench_seconds || 0.0) +
              Process.clock_gettime(Process::CLOCK_MONOTONIC) - benchmark_start
          end
        end

        def reset!
          if @restore_bench_count
            warn format("[rewindly-bench] Rails fixture restore pid=%d calls=%d total_ms=%.2f",
              Process.pid, @restore_bench_count, @restore_bench_seconds * 1000)
            @restore_bench_count = @restore_bench_seconds = nil
          end
          @prepared = false
          @fixture_tables = nil
          @baseline_tables = nil
          @baseline_positions = nil
          @loaded_fixtures = nil
          @baseline_rows = nil
          @baseline_upsert_sql = nil
          @primary_keys = nil
          @dependent_tables = nil
          @mutating_dependent_tables = nil
          @restore_all_dependents = nil
        end

        private

        def build_fixture_sets(test_case)
          fixture_paths = test_case.fixture_paths.map(&:to_s)
          fixture_path_glob = "{#{fixture_paths.join(',')}}"
          class_names = test_case.fixture_class_names.stringify_keys

          test_case.fixture_table_names.map do |fixture_name|
            ActiveRecord::FixtureSet.new(
              nil,
              fixture_name,
              class_names[fixture_name],
              File.join(fixture_path_glob, fixture_name)
            )
          end
        end

        def add_fixture_tables_to_exceptions!
          configured = Rewindly::Rails.configuration.except_tables
          unless configured.is_a?(Hash)
            raise ConfigurationError, "except_tables must be a Hash"
          end
          exceptions = configured.dup

          fixture_tables.each do |table|
            value = exceptions.fetch(table, {})
            value = value.transform_keys(&:to_sym) if value.respond_to?(:transform_keys)
            exceptions[table] = value.merge(cached: true)
          end
          Rewindly::Rails.configuration.except_tables = exceptions
        end

        def cached_exception_tables
          Rewindly::Rails.configuration.except_tables.filter_map do |table, value|
            value = value.transform_keys(&:to_sym) if value.respond_to?(:transform_keys)
            normalize_table(table) if value.fetch(:cached, false)
          end.uniq.sort
        end

        def capture_baseline!
          connection = ActiveRecord::Base.connection
          @baseline_positions = tracked_baseline_tables.each_with_index.to_h
          @baseline_upsert_sql = {}
          @baseline_rows = tracked_baseline_tables.to_h do |table|
            quoted_table = connection.quote_table_name(table)
            [table, connection.select_all("SELECT * FROM #{quoted_table}")]
          end
          @primary_keys = tracked_baseline_tables.to_h do |table|
            [table, primary_keys_for(connection, table)]
          end
          @dependent_tables, @mutating_dependent_tables = build_dependency_graphs(connection)
        end

        def primary_keys_for(connection, table)
          keys = connection.respond_to?(:primary_keys) ? connection.primary_keys(table) : nil
          keys = [connection.primary_key(table)] if Array(keys).empty?
          keys = Array(keys).compact.map(&:to_s)
          return keys unless keys.empty?

          raise ConfigurationError, "preload_fixtures requires a primary key on #{table}"
        end

        def build_dependency_graphs(connection)
          all_dependents = {}
          mutating_dependents = {}
          tracked_baseline_tables.each do |child|
            connection.foreign_keys(child).each do |foreign_key|
              parent = normalize_table(foreign_key.to_table)
              (all_dependents[parent] ||= []) << child
              (mutating_dependents[parent] ||= []) << child if foreign_key_mutates_dependent?(foreign_key)
            end
          end
          [all_dependents, mutating_dependents]
        end

        def foreign_key_mutates_dependent?(foreign_key)
          options = foreign_key.options
          actions = [options[:on_delete], options[:on_update]].compact.map(&:to_sym)
          # nil is the adapter's default NO ACTION. Explicit NO ACTION and
          # RESTRICT also cannot mutate the dependent row. Unknown actions are
          # retained so new adapters/actions fail closed.
          actions.any? { |action| !%i[no_action restrict].include?(action) }
        end

        def restoration_tables(touched_tables)
          dependency_graph = if @restore_all_dependents
            @dependent_tables
          else
            @mutating_dependent_tables
          end
          pending = touched_tables.map { |table| normalize_table(table) }
          selected = {}

          until pending.empty?
            table = pending.shift
            next if selected[table]

            selected[table] = true
            pending.concat(Array(dependency_graph[table]))
          end

          if @baseline_positions && selected.size < @baseline_positions.size
            return selected.keys.select { |table| @baseline_positions.key?(table) }
              .sort_by { |table| @baseline_positions.fetch(table) }
          end

          tracked_baseline_tables.select { |table| selected[table] }
        end

        def tracked_baseline_tables
          @baseline_tables || fixture_tables || []
        end

        def restore_mysql(connection, statements, disable_checks:)
          return restore_mysql_without_checks(connection, statements) if disable_checks

          statements.each_with_index do |statement, index|
            connection.execute(statement, "Rewindly fixture restore")
          rescue ActiveRecord::InvalidForeignKey
            # MySQL has already executed the earlier statements. Retry only
            # the failed statement and the suffix with checks disabled.
            return restore_mysql_without_checks(connection, statements.drop(index))
          end
        end

        def restore_mysql_without_checks(connection, statements)
          connection.disable_referential_integrity do
            statements.each { |statement| connection.execute(statement, "Rewindly fixture restore") }
          end
        end

        def restore_sql(statements)
          statements.length == 1 ? statements.first : statements.join(";\n")
        end

        def restore_postgresql(connection, tables, upsert_statements, disable_triggers: false)
          unless disable_triggers
            sql = restore_sql(upsert_statements)
            # The adapter manages prepared statements across reconnects. A
            # multi-table restore must stay in one atomic simple-query batch.
            if upsert_statements.length == 1 && sql.bytesize >= 4096 && connection.prepared_statements?
              connection.exec_query(sql, "Rewindly fixture restore", [], prepare: true)
            else
              connection.execute(sql, "Rewindly fixture restore")
            end
            return
          end

          restore_postgresql_with_disabled_triggers(connection, tables, upsert_statements)
        rescue ActiveRecord::InvalidForeignKey
          restore_postgresql_with_disabled_triggers(connection, tables, upsert_statements)
        end

        def restore_postgresql_with_disabled_triggers(connection, tables, upsert_statements)
          disable_triggers = tables.map do |table|
            "ALTER TABLE #{connection.quote_table_name(table)} DISABLE TRIGGER ALL"
          end
          enable_triggers = tables.map do |table|
            "ALTER TABLE #{connection.quote_table_name(table)} ENABLE TRIGGER ALL"
          end
          statements = disable_triggers + upsert_statements + enable_triggers

          # PostgreSQL executes all statements in one simple-query message as
          # one implicit transaction. If any statement fails, trigger state and
          # fixture changes are rolled back together.
          connection.execute(statements.join(";\n"), "Rewindly fixture restore")
        rescue ActiveRecord::ActiveRecordError
          # Preserve Rails' diagnostic/fallback behavior for adapters or roles
          # that cannot disable triggers with the scoped batch.
          connection.disable_referential_integrity do
            connection.execute(restore_sql(upsert_statements), "Rewindly fixture restore")
          end
        end

        def referentially_ordered_tables(tables)
          dependency_graph = @dependent_tables || {}
          return tables if tables.length == 1 && !Array(dependency_graph[tables.first]).include?(tables.first)

          selected = tables.to_h { |table| [table, true] }
          indegree = tables.to_h { |table| [table, 0] }

          tables.each do |parent|
            Array(dependency_graph[parent]).each do |child|
              indegree[child] += 1 if selected[child]
            end
          end

          pending = tables.select { |table| indegree[table].zero? }
          ordered = []
          until pending.empty?
            parent = pending.shift
            ordered << parent
            Array(dependency_graph[parent]).each do |child|
              next unless selected[child]

              indegree[child] -= 1
              pending << child if indegree[child].zero?
            end
          end

          ordered.length == tables.length ? ordered : nil
        end

        def upsert_baseline_sql(connection, table)
          @baseline_upsert_sql ||= {}
          cache = (@baseline_upsert_sql[connection.adapter_name] ||= {})
          cache.fetch(table) { cache[table] = build_upsert_baseline_sql(connection, table) }
        end

        def build_upsert_baseline_sql(connection, table)
          result = @baseline_rows.fetch(table)
          return if result.rows.empty?

          columns = result.columns
          primary_keys = @primary_keys.fetch(table)
          quoted_table = connection.quote_table_name(table)
          quoted_columns = columns.map { |column| connection.quote_column_name(column) }
          values = result.rows.map do |row|
            "(#{row.map { |value| connection.quote(value) }.join(', ')})"
          end
          update_columns = columns - primary_keys

          conflict_clause = case connection.adapter_name.downcase
          when /postgres/
            postgres_conflict_clause(connection, table, primary_keys, update_columns)
          when /mysql/
            mysql_conflict_clause(connection, primary_keys, update_columns)
          else
            raise ConfigurationError,
              "preload_fixtures is not supported by the #{connection.adapter_name} adapter"
          end

          <<~SQL.chomp
            INSERT INTO #{quoted_table} (#{quoted_columns.join(', ')})
            VALUES #{values.join(', ')}
            #{conflict_clause}
          SQL
        end

        def postgres_conflict_clause(connection, table, primary_keys, update_columns)
          quoted_primary_keys = primary_keys.map { |column| connection.quote_column_name(column) }
          return "ON CONFLICT (#{quoted_primary_keys.join(', ')}) DO NOTHING" if update_columns.empty?

          assignments = update_columns.map do |column|
            quoted = connection.quote_column_name(column)
            "#{quoted} = EXCLUDED.#{quoted}"
          end
          clause = "ON CONFLICT (#{quoted_primary_keys.join(', ')}) DO UPDATE SET #{assignments.join(', ')}"
          types = connection.columns(table).to_h do |column|
            [column.name, column.sql_type.sub(/\(\d+(?:,\s*\d+)?\)/, "")]
          end
          # PostgreSQL accepts values such as json and xml in an UPDATE but has
          # no equality operator for them. Unknown/custom types get the same
          # unconditional upsert so restoration never depends on guessing.
          return clause unless update_columns.all? { |column| POSTGRES_COMPARABLE_TYPES.include?(types[column]) }

          quoted_table = connection.quote_table_name(table)
          changed = update_columns.map do |column|
            quoted = connection.quote_column_name(column)
            "#{quoted_table}.#{quoted} IS DISTINCT FROM EXCLUDED.#{quoted}"
          end
          "#{clause} WHERE #{changed.join(' OR ')}"
        end

        def mysql_conflict_clause(connection, primary_keys, update_columns)
          if update_columns.empty?
            quoted = connection.quote_column_name(primary_keys.first)
            return "ON DUPLICATE KEY UPDATE #{quoted} = #{quoted}"
          end

          assignments = update_columns.map do |column|
            quoted = connection.quote_column_name(column)
            "#{quoted} = VALUES(#{quoted})"
          end
          "ON DUPLICATE KEY UPDATE #{assignments.join(', ')}"
        end

        def normalize_table(table)
          return table if table.is_a?(String) && !table.empty? && !table.match?(/["`.]/)

          table.to_s.delete('"`').split(".").last
        end
      end

      module TestFixtures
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

          Rewindly::Rails.start_test(name)
          @rewindly_test_started = true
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
