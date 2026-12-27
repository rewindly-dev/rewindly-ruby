# frozen_string_literal: true

module Rewindly
  module Rails
    module FixtureRestore
      private

      # The next group's before(:context) has already run. Only remove keys
      # captured when Rails loaded the previous fixture set.
      def remove_fixture_rows(tables)
        return if tables.empty?

        connection = ActiveRecord::Base.connection
        statements = tables.filter_map { |table| delete_fixture_sql(connection, table) }
        return if statements.empty?

        connection.transaction(requires_new: true) do
          connection.disable_referential_integrity do
            statements.each { |sql| connection.delete(sql, "Rewindly fixture cleanup") }
          end
        end
      end

      def delete_fixture_sql(connection, table)
        result = @baseline_rows.fetch(table)
        return if result.rows.empty?

        keys = @primary_keys.fetch(table)
        positions = keys.map { |key| result.columns.index(key) }
        values = quoted_rows(connection, result.rows.map { |row| row.values_at(*positions) })
        columns = quote_columns(connection, keys).join(", ")
        "DELETE FROM #{connection.quote_table_name(table)} WHERE (#{columns}) IN (#{values.join(', ')})"
      end

      def execute_restore(connection, tables, statements, disable_checks:)
        if connection.adapter_name.downcase.match?(/postgres/)
          restore_postgresql(connection, tables, statements, disable_triggers: disable_checks)
        else
          restore_mysql(connection, statements, disable_checks: disable_checks)
        end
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
    end
    private_constant :FixtureRestore
  end
end
