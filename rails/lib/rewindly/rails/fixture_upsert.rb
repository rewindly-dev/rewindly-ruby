# frozen_string_literal: true

module Rewindly
  module Rails
    module FixtureUpsert
      private

      POSTGRES_COMPARABLE_TYPES = [
        "bigint", "boolean", "bytea", "character", "character varying", "date",
        "double precision", "integer", "interval", "jsonb", "numeric", "real",
        "smallint", "text", "time without time zone", "time with time zone",
        "timestamp without time zone", "timestamp with time zone", "uuid"
      ].freeze
      private_constant :POSTGRES_COMPARABLE_TYPES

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
        quoted_columns = quote_columns(connection, columns)
        values = quoted_rows(connection, result.rows)
        update_columns = columns - primary_keys

        conflict_clause = upsert_conflict_clause(connection, table, primary_keys, update_columns)

        <<~SQL.chomp
          INSERT INTO #{quoted_table} (#{quoted_columns.join(', ')})
          VALUES #{values.join(', ')}
          #{conflict_clause}
        SQL
      end

      def quote_columns(connection, columns)
        columns.map { |column| connection.quote_column_name(column) }
      end

      def quoted_rows(connection, rows)
        rows.map do |row|
          "(#{row.map { |value| connection.quote(value) }.join(', ')})"
        end
      end

      def upsert_conflict_clause(connection, table, primary_keys, update_columns)
        case connection.adapter_name.downcase
        when /postgres/
          postgres_conflict_clause(connection, table, primary_keys, update_columns)
        when /mysql|trilogy/
          mysql_conflict_clause(connection, primary_keys, update_columns)
        else
          raise ConfigurationError,
                "preload_fixtures is not supported by the #{connection.adapter_name} adapter"
        end
      end

      def postgres_conflict_clause(connection, table, primary_keys, update_columns)
        quoted_primary_keys = quote_columns(connection, primary_keys)
        return "ON CONFLICT (#{quoted_primary_keys.join(', ')}) DO NOTHING" if update_columns.empty?

        assignments = update_columns.map do |column|
          quoted = connection.quote_column_name(column)
          "#{quoted} = EXCLUDED.#{quoted}"
        end
        clause = "ON CONFLICT (#{quoted_primary_keys.join(', ')}) DO UPDATE SET #{assignments.join(', ')}"
        return clause unless comparable_columns?(connection, table, update_columns)

        quoted_table = connection.quote_table_name(table)
        changed = update_columns.map do |column|
          quoted = connection.quote_column_name(column)
          "#{quoted_table}.#{quoted} IS DISTINCT FROM EXCLUDED.#{quoted}"
        end
        "#{clause} WHERE #{changed.join(' OR ')}"
      end

      def comparable_columns?(connection, table, update_columns)
        types = connection.columns(table).to_h do |column|
          [column.name, column.sql_type.sub(/\(\d+(?:,\s*\d+)?\)/, "")]
        end
        # PostgreSQL accepts values such as json and xml in an UPDATE but has
        # no equality operator for them. Unknown/custom types get the same
        # unconditional upsert so restoration never depends on guessing.
        update_columns.all? { |column| POSTGRES_COMPARABLE_TYPES.include?(types[column]) }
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
    end
    private_constant :FixtureUpsert
  end
end
