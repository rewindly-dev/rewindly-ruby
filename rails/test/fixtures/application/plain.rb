# frozen_string_literal: true

require_relative "boot"
if ENV["OMIT_TEST_HELP"] == "1"
  require "minitest/autorun"
else
  require "rails/test_help"
end
require "rewindly/rails/minitest"
require_relative "upstream_event"

if ActiveSupport::TestCase.respond_to?(:use_transactional_tests=)
  ActiveSupport::TestCase.use_transactional_tests = Rewindly::Rails.transactional_tests?
end
Rewindly::Rails.configuration.except_tables = { "rewindly_process_events" => { cached: true } }
Rewindly::Rails.setup { RewindlyProcessEvent.create!(id: 1, payload: "seed") }

class PlainTest < Minitest::Test
  2.times do |index|
    define_method("test_seed_#{index}") do
      assert_equal ["seed"], UpstreamEvent.pluck(:payload)
      RewindlyProcessEvent.delete_all
      RewindlyProcessEvent.create!(id: 2, payload: "temporary")
      assert_equal ["temporary"], UpstreamEvent.pluck(:payload)
    end
  end
end
