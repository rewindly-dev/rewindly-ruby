# frozen_string_literal: true

require "json"
require "pg"
require "active_record"
require "active_record/fixtures"
require "active_support/test_case"

database_config = JSON.parse(ENV.fetch("REWINDLY_SPLIT_DATABASE_CONFIG"))
ActiveRecord::Base.establish_connection(database_config)
ActiveSupport::TestCase.include(ActiveRecord::TestFixtures)

# Exercise the real framework adapter and DB driver without an application.
module Rails
  class << self
    attr_accessor :configuration
  end
end
Rails.configuration = Struct.new(:database_configuration).new({ "test" => database_config })

require "rewindly/rails"
Rewindly::Rails.configure do |config|
  config.enabled = true
  config.db_type = :postgres
  config.http_addr = ENV.fetch("REWINDLY_SPLIT_HTTP_ADDR")
  config.base_port = ENV.fetch("REWINDLY_SPLIT_PROXY_PORT").to_i
  config.preload_fixtures = ENV["REWINDLY_SPLIT_PRELOAD"] == "1"
end
