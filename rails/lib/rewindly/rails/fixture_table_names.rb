# frozen_string_literal: true

module Rewindly
  module Rails
    module FixtureTableNames
      private

      def fixture_table_names(fixtures)
        names = fixtures.values.flat_map do |set|
          set.rewindly_table_names || raise(ConfigurationError, "Missing table names for loaded fixtures")
        end
        names.map { |name| normalize_table(name) }.uniq.sort.freeze
      end

      def register_fixture_tables(tables)
        @fixture_tables = tables
        @baseline_tables = (cached_exception_tables | tables).sort.freeze
        { except_tables: tables.to_h { |name| [name, { cached: true }] } }
      end

      # Only a visible relation can be referenced without its schema. Resolve
      # aliases once per worker so other.items never maps to public.items.
      def table_aliases(connection)
        return {} if tracked_baseline_tables.empty?

        names = tracked_baseline_tables.map { |table| table.split(".").last }.uniq
        visible_tables(connection, names).each_with_object({}) do |(schema, name), aliases|
          qualified = "#{schema}.#{name}"
          aliases[qualified] = name if @baseline_positions.key?(name)
          aliases[name] = qualified if @baseline_positions.key?(qualified)
        end
      end

      def visible_tables(connection, names)
        unless connection.adapter_name == "PostgreSQL"
          database = connection.current_database
          return names.map { |name| [database, name] }
        end

        quoted_names = names.map { |name| connection.quote(name) }.join(", ")
        connection.select_rows(<<~SQL)
          SELECT n.nspname, c.relname
          FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          WHERE c.relname IN (#{quoted_names}) AND pg_catalog.pg_table_is_visible(c.oid)
        SQL
      end

      def baseline_table_name(table)
        name = normalize_table(table)
        @table_aliases&.fetch(name, name) || name
      end

      def normalize_table(table)
        return table if table.is_a?(String) && !table.empty? && !table.match?(/["`]/)

        table.to_s.delete('"`')
      end
    end
    private_constant :FixtureTableNames
  end
end
