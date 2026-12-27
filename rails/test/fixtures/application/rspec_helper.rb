# frozen_string_literal: true

require_relative "boot"
require "rspec/rails"
require "rewindly/rails/rspec"

RSpec.configure do |config|
  config.order = :defined
  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
  if config.respond_to?(:fixture_paths=)
    config.fixture_paths = [__dir__]
  else
    config.fixture_path = __dir__
  end
end
