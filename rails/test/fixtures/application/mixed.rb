# frozen_string_literal: true

require_relative "boot"
require "rails/test_help"
require "rewindly/rails/minitest"
require_relative "upstream_event"

ActiveSupport::TestCase.use_transactional_tests = Rewindly::Rails.transactional_tests?

# Run these as separate Minitest cases outside Rails' setup/teardown boundary.
class PlainWriter < Minitest::Test
  def before_first_load
    assert_empty UpstreamEvent.pluck(:payload)
    RewindlyProcessEvent.create!(id: 1, payload: "removed")
    assert_equal 1, RewindlyProcessEvent.delete_all
    RewindlyProcessEvent.create!(id: 2, payload: "temporary")
    assert_equal ["temporary"], UpstreamEvent.pluck(:payload)
  end

  def change_fixture
    assert_equal ["original"], UpstreamEvent.pluck(:payload)
    RewindlyProcessEvent.update_all(payload: "changed")
    assert_equal ["changed"], UpstreamEvent.pluck(:payload)
  end

  def replace_fixture
    assert_equal ["original"], UpstreamEvent.pluck(:payload)
    RewindlyProcessEvent.delete_all
    RewindlyProcessEvent.create!(id: 2, payload: "temporary")
    assert_equal ["temporary"], UpstreamEvent.pluck(:payload)
  end
end

class MixedTest < ActiveSupport::TestCase
  if respond_to?(:fixture_paths=)
    self.fixture_paths = [__dir__]
  else
    self.fixture_path = __dir__
  end
  fixtures :rewindly_process_events

  def self.plain_first?
    true
  end

  def before_setup
    if self.class.plain_first? && !Rewindly::Rails::FixtureLifecycle.loaded?
      run_plain(:before_first_load)
      assert_empty UpstreamEvent.pluck(:payload)
    end
    super
  end

  2.times do |index|
    test "fixture access #{index}" do
      assert_equal "original", rewindly_process_events(:original).payload
    end
  end

  def after_teardown
    super
    run_plain(:change_fixture)
    run_plain(:replace_fixture)
    assert_equal ["original"], UpstreamEvent.pluck(:payload)
  end

  private

  def run_plain(name)
    result = Minitest.run_one_method(PlainWriter, name.to_s)
    assert result.passed?, result.to_s
  end
end
