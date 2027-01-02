# frozen_string_literal: true

require_relative "boot"
require "rails/test_help"
require "rewindly/rails/minitest"

ActiveSupport::TestCase.use_transactional_tests = Rewindly::Rails.transactional_tests?

class CommittedTest < ActiveSupport::TestCase
  if respond_to?(:fixture_paths=)
    self.fixture_paths = [__dir__]
  else
    self.fixture_path = __dir__
  end
  fixtures :rewindly_process_events if ENV["PRELOAD"] == "1"

  2.times do |index|
    test "committed write #{index}" do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      assert_equal Integer(ENV.fetch("PROXY_PORT")), config.fetch(:port)
      refute config.key?(:socket)
      if ENV["PRELOAD"] == "1"
        assert_equal ["original"], RewindlyProcessEvent.pluck(:payload)
        db = ActiveRecord::Base.connection
        table = db.quote_table_name("#{db.current_database}.rewindly_process_events")
        db.execute("UPDATE #{table} SET payload = 'changed'")
        assert_equal ["changed"], RewindlyProcessEvent.pluck(:payload)
      else
        assert_empty RewindlyProcessEvent.pluck(:payload)
      end
      RewindlyProcessEvent.create!(payload: "temporary")
    end
  end
end
