# frozen_string_literal: true

module Rewindly
  module Rails
    module FixtureDependencies
      private

      def restoration_tables(touched_tables)
        selected = dependent_closure(touched_tables)
        if @baseline_positions && selected.size < @baseline_positions.size
          return selected.keys.select { |table| @baseline_positions.key?(table) }
                         .sort_by { |table| @baseline_positions.fetch(table) }
        end

        tracked_baseline_tables.select { |table| selected[table] }
      end

      def dependent_closure(touched_tables)
        dependency_graph = if @restore_all_dependents
                             @dependent_tables
                           else
                             @mutating_dependent_tables
                           end
        pending = touched_tables.map { |table| baseline_table_name(table) }
        selected = {}

        until pending.empty?
          table = pending.shift
          next if selected[table]

          selected[table] = true
          pending.concat(Array(dependency_graph[table]))
        end

        selected
      end

      def tracked_baseline_tables
        @baseline_tables || fixture_tables || []
      end

      def referentially_ordered_tables(tables)
        dependency_graph = @dependent_tables || {}
        return tables if tables.length == 1 && !Array(dependency_graph[tables.first]).include?(tables.first)

        indegree = dependency_counts(tables, dependency_graph)
        order_by_dependencies(tables, dependency_graph, indegree)
      end

      def dependency_counts(tables, dependency_graph)
        indegree = tables.to_h { |table| [table, 0] }

        tables.each do |parent|
          Array(dependency_graph[parent]).each do |child|
            indegree[child] += 1 if indegree.key?(child)
          end
        end

        indegree
      end

      def enqueue_ready_children(children, indegree, pending)
        Array(children).each do |child|
          next unless indegree.key?(child)

          indegree[child] -= 1
          pending << child if indegree[child].zero?
        end
      end

      def order_by_dependencies(tables, dependency_graph, indegree)
        pending = tables.select { |table| indegree[table].zero? }
        ordered = []
        until pending.empty?
          parent = pending.shift
          ordered << parent
          enqueue_ready_children(dependency_graph[parent], indegree, pending)
        end

        ordered.length == tables.length ? ordered : nil
      end
    end
    private_constant :FixtureDependencies
  end
end
