# frozen_string_literal: true

module Rewindly
  module Rails
    module FixtureBaseline
      def loaded?
        !@loaded_fixtures.nil?
      end

      def preload_rspec!(key, &)
        return @loaded_fixtures if loaded? && @rspec_key == key

        defer_table_discovery!
        ActiveRecord::FixtureSet.reset_cache
        previous_tables = loaded? ? @fixture_tables : []
        fixtures, tables, keys = load_validated_fixtures(&)
        @loaded_fixtures = nil
        remove_fixture_rows(previous_tables - tables)
        options = register_fixture_tables(tables)
        capture_baseline!(keys)
        Rewindly::Rails.setup_completed(**options)
        @rspec_key = key
        @loaded_fixtures = fixtures
      end

      private

      # Rails inserts the whole set before returning the expanded table names.
      # Roll back every insert if any key is missing. The daemon reads the
      # committed rows on another connection after this transaction ends.
      def load_validated_fixtures
        connection = ActiveRecord::Base.connection
        connection.transaction(requires_new: true) do
          fixtures = yield
          tables = fixture_table_names(fixtures)
          keys = baseline_primary_keys(connection, cached_exception_tables | tables)
          [fixtures, tables, keys]
        end
      end

      def build_fixture_sets(test_case)
        fixture_paths = test_case.respond_to?(:fixture_paths) ? test_case.fixture_paths : [test_case.fixture_path]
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
        raise ConfigurationError, "except_tables must be a Hash" unless configured.is_a?(Hash)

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

      def capture_baseline!(keys = nil)
        connection = ActiveRecord::Base.connection
        @baseline_positions = tracked_baseline_tables.each_with_index.to_h
        @table_aliases = table_aliases(connection)
        @baseline_upsert_sql = {}
        @baseline_rows = tracked_baseline_tables.to_h do |table|
          [table, baseline_rows(connection, table)]
        end
        @primary_keys = keys || baseline_primary_keys(connection, tracked_baseline_tables)
        @dependent_tables, @mutating_dependent_tables = build_dependency_graphs(connection)
      end

      def baseline_rows(connection, table)
        # The database recomputes generated columns on insert and update.
        writable = connection.columns(table).reject(&:virtual?).map(&:name)
        projection = quote_columns(connection, writable).join(", ")
        connection.select_all("SELECT #{projection} FROM #{connection.quote_table_name(table)}")
      end

      def baseline_primary_keys(connection, tables)
        tables.to_h { |table| [table, primary_keys_for(connection, table)] }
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
            parent = baseline_table_name(foreign_key.to_table)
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
    end
    private_constant :FixtureBaseline
  end
end
