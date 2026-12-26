# frozen_string_literal: true

require "minitest/autorun"
require_relative "database"
require "rewindly/rails/minitest"

module ActiveSupport
  class TestCase
    self.use_transactional_tests = Rewindly::Rails.transactional_tests?
  end
end

class DefaultModeTest < ActiveSupport::TestCase
  2.times do |index|
    test "committed write #{index}" do
      db = ActiveRecord::Base.connection
      assert_equal 0, db.select_value("SELECT COUNT(*) FROM partition_events")
      db.execute("INSERT INTO partition_events (payload) VALUES ('minitest')")
    end
  end
end
