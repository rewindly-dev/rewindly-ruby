# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "active_record"
require "active_support/test_case"
require "active_record/fixtures"
require "rewindly/rails"

def record_selection_event(event)
  File.open(ENV.fetch("REWINDLY_SELECTION_EVENTS"), "a") do |file|
    file.puts(JSON.generate(event))
  end
end

# Exercise the actual Rails/Minitest hooks without starting an external daemon
# or requiring a database. The fixture boundary records Rails' isolation choice.
ActiveSupport::TestCase.include(ActiveRecord::TestFixtures)
ActiveSupport::TestCase.class_eval do
  private

  def setup_fixtures(*)
    record_selection_event(["fixtures", self.class.name, name, run_in_transaction?])
  end

  def teardown_fixtures
    record_selection_event(["fixture_teardown", name])
    raise "fixture teardown failed" if ENV["REWINDLY_SELECTION_FIXTURE_TEARDOWN_FAILURE"] == "1"
  end
end

Rewindly::Rails.configure do |config|
  config.enabled = ENV["REWINDLY_SELECTION_DISABLED"] != "1"
  config.db_type = :postgres
  config.preload_fixtures = ENV["REWINDLY_SELECTION_PRELOAD"] == "1"
end

module Rewindly
  module Rails
    class << self
      def start_daemon
        record_selection_event(["daemon"])
        @daemon = Object.new
      end

      def start
        record_selection_event(["session"])
        @session = Object.new
      end

      def reconnect_active_record
        record_selection_event(["reconnect"])
      end

      def start_test(name)
        record_selection_event(["start", name])
      end

      def end_test
        record_selection_event(["end"])
        { restore_tables: [], restore_all_dependents: false }
      end

      def stop
        record_selection_event(["stop"])
        @daemon = @session = nil
      end
    end
  end
end

require "rewindly/rails/minitest"

# Legacy integration requires a suite-wide opt-out of Rails transactions.
ActiveSupport::TestCase.use_transactional_tests = false if Rewindly::Rails.configuration.test_mode == :all

class SelectionBase < ActiveSupport::TestCase
  # A per-database override must also be disabled in proxy tests.
  if respond_to?(:database_transactions_config=)
    self.database_transactions_config = Rewindly::Rails.configuration.split_tests? ? { primary: true } : {}
  end

  setup { record_selection_event(["setup", name]) }
  teardown do
    record_selection_event(["teardown", name])
    raise "teardown failed" if ENV["REWINDLY_SELECTION_TEARDOWN_FAILURE"] == "1"
  end
end

class MixedSelectionTest < SelectionBase
  test "direct" do
    record_selection_event(["test", self.class.name, name])
    assert_equal Rewindly::Rails.configuration.direct_tests?, use_transactional_tests
  end

  rewindly_test "tagged" do
    record_selection_event(["test", self.class.name, name])
    assert true
  end

  def test_explicit
    record_selection_event(["test", self.class.name, name])
    assert true
  end
  rewindly :test_explicit
end

class InheritedSelectionTest < MixedSelectionTest
  rewindly_test "child tagged" do
    record_selection_event(["test", self.class.name, name])
    assert true
  end
end

class SiblingSelectionTest < MixedSelectionTest
  test "sibling direct" do
    record_selection_event(["test", self.class.name, name])
    assert true
  end
end

class ClassSelectionTest < SelectionBase
  rewindly

  test "class tagged" do
    record_selection_event(["test", self.class.name, name])
    assert true
  end
end

class InheritedClassSelectionTest < ClassSelectionTest
  test "inherited class tagged" do
    record_selection_event(["test", self.class.name, name])
    assert true
  end
end

# Plain Ruby tests must use the proxy even when Rails test classes are loaded.
class PlainSelectionTest < Minitest::Test
  def setup
    record_selection_event(["setup", name])
  end

  def teardown
    record_selection_event(["teardown", name])
  end

  def test_plain_direct
    record_selection_event(["test", self.class.name, name])
    assert_equal Rewindly::Rails.configuration.direct_tests?, Rewindly::Rails.session.nil?
  end

  rewindly_test "plain tagged" do
    record_selection_event(["test", self.class.name, name])
    assert Rewindly::Rails.session
  end
end

if ENV["REWINDLY_SELECTION_NESTED"] == "1"
  class NestedSelectionTest < SelectionBase
    rewindly_test "outer" do
      inner = Minitest::Test.new("test_body")
      inner.define_singleton_method(:setup) { record_selection_event(["inner_setup"]) }
      inner.define_singleton_method(:test_body) { record_selection_event(["inner_body"]) }
      inner.define_singleton_method(:teardown) { record_selection_event(["inner_teardown"]) }
      assert_empty inner.run.failures
      record_selection_event(["outer_resumed"])
    end
  end
end

if ENV["REWINDLY_SELECTION_THREADS"] == "1"
  ActiveSupport::TestCase.parallelize(workers: 2, with: :threads, threshold: 0)
end

if ENV["REWINDLY_SELECTION_PROCESSES"] == "1"
  ActiveSupport::TestCase.parallelize(workers: 2, with: :processes, threshold: 0)
  ActiveSupport::TestCase.parallelize_setup do |worker|
    record_selection_event(["worker_setup", worker])
    Rewindly::Rails.setup { record_selection_event(["worker_seed", worker]) }
  end
end

if ENV["REWINDLY_SELECTION_LINE"]
  require "rails/test_unit/line_filtering"
  require "rails/test_unit/runner"
  Minitest::Test.extend(Rails::LineFiltering)
  Rails::TestUnit::Runner.filters << [__FILE__, [ENV.fetch("REWINDLY_SELECTION_LINE")]]
end

# Requiring the integration must defer daemon startup until test discovery.
record_selection_event(["loaded"])
