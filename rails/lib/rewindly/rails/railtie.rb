# frozen_string_literal: true

module Rewindly
  module Rails
    class Railtie < ::Rails::Railtie
      config.rewindly = ActiveSupport::OrderedOptions.new

      initializer "rewindly.configure" do |app|
        Rewindly::Rails.configure do |config|
          # Allow configuration via Rails config
          rails_config = app.config.rewindly

          config.binary = rails_config.binary if rails_config.key?(:binary)
          config.http_addr = rails_config.http_addr if rails_config.key?(:http_addr)
          config.upstream = rails_config.upstream if rails_config.key?(:upstream)
          config.database = rails_config.database if rails_config.key?(:database)
          config.user = rails_config.user if rails_config.key?(:user)
          config.password = rails_config.password if rails_config.key?(:password)
          config.base_port = rails_config.base_port if rails_config.key?(:base_port)
          config.log_level = rails_config.log_level if rails_config.key?(:log_level)
          config.start_timeout = rails_config.start_timeout if rails_config.key?(:start_timeout)
          config.db_type = rails_config.db_type if rails_config.key?(:db_type)
          config.enabled = rails_config.enabled if rails_config.key?(:enabled)
          config.search_path = rails_config.search_path if rails_config.key?(:search_path)
        end
      end

      generators do
        require_relative "generators/install_generator"
      end
    end
  end
end
