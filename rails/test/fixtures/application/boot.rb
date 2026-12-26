# frozen_string_literal: true

require "rails"
require "active_record/railtie"
require "rewindly/rails"

class AcceptanceApplication < Rails::Application
  config.root = ENV.fetch("APP_ROOT")
  config.eager_load = false
  config.secret_key_base = "acceptance" * 10
  config.active_record.maintain_test_schema = false
  config.rewindly.base_port = Integer(ENV.fetch("PROXY_PORT"))
  config.rewindly.http_addr = ENV.fetch("HTTP_ADDR")
end

Rails.application.initialize!
Rewindly::Rails.configure do |config|
  config.preload_fixtures = ENV["PRELOAD"] == "1"
end

class RewindlyProcessEvent < ActiveRecord::Base
end
