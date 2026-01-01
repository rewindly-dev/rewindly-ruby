# frozen_string_literal: true

require "rails/generators"

module Rewindly
  module Rails
    module Generators
      class InstallGenerator < ::Rails::Generators::Base
        source_root File.expand_path("templates", __dir__)

        desc "Install Rewindly Rails integration"

        def create_initializer
          create_file "config/initializers/rewindly.rb", <<~RUBY
            # frozen_string_literal: true

            # Rewindly configuration
            # See: https://github.com/rewindly-dev/rewindly-ruby/tree/main/rails
            #
            # Most settings are auto-detected. Available options:
            # Rails.application.config.rewindly.log_level = "debug"  # default: "warn"
          RUBY
        end

        def setup_test_framework
          if minitest?
            setup_minitest
          elsif rspec?
            setup_rspec
          else
            say "Could not detect test framework. Please add manually:", :yellow
            say "  RSpec: require 'rewindly/rails/rspec' in spec/rails_helper.rb"
            say "  Minitest: require 'rewindly/rails/minitest' in test/test_helper.rb"
          end
        end

        def show_readme
          say ""
          say "Rewindly Rails has been installed!", :green
          say ""
          say "Make sure rewindlyd binary is available in your PATH.", :yellow
          say "Run tagged tests separately with bundle exec rewindly-test bin/rails test"
          say "  or bundle exec rewindly-test bundle exec rspec."
          say ""
        end

        private

        def minitest?
          File.exist?(::Rails.root.join("test/test_helper.rb"))
        end

        def setup_minitest
          helper_path = "test/test_helper.rb"
          require_line = "require 'rewindly/rails/minitest'"

          if File.read(::Rails.root.join(helper_path)).match?(/require ["']rewindly\/rails\/minitest["']/)
            say "Minitest already configured", :yellow
          else
            inject_into_file helper_path, after: /^require ["']rails\/test_help["']\r?\n/ do
              "#{require_line}\n"
            end
            say "Added Rewindly to #{helper_path}", :green
          end

          transactional_setting = "self.use_transactional_tests = Rewindly::Rails.transactional_tests?"
          helper = File.read(::Rails.root.join(helper_path))
          unless helper.include?(transactional_setting)
            if helper.match?(/self\.use_transactional_tests\s*=\s*(true|false)\b/)
              gsub_file helper_path, /self\.use_transactional_tests\s*=\s*(true|false)\b/, transactional_setting
            else
              append_to_file helper_path, <<~RUBY

                class ActiveSupport::TestCase
                  #{transactional_setting}
                end
              RUBY
            end
          end
        end

        def rspec?
          File.exist?(::Rails.root.join("spec/rails_helper.rb"))
        end

        def setup_rspec
          helper_path = "spec/rails_helper.rb"
          require_line = "require 'rewindly/rails/rspec'"

          if File.read(::Rails.root.join(helper_path)).match?(/require ["']rewindly\/rails\/rspec["']/)
            say "RSpec already configured", :yellow
          else
            inject_into_file helper_path, after: /^require ["']rspec\/rails["']\r?\n/ do
              "#{require_line}\n"
            end
            say "Added Rewindly to #{helper_path}", :green
          end

          helper = File.read(::Rails.root.join(helper_path))
          unless helper.include?("use_transactional_fixtures = Rewindly::Rails.transactional_tests?")
            if helper.match?(/\b\w+\.use_transactional_fixtures\s*=\s*(true|false)\b/)
              gsub_file helper_path, /(\b\w+\.use_transactional_fixtures)\s*=\s*(true|false)\b/,
                '\1 = Rewindly::Rails.transactional_tests?'
            else
              append_to_file helper_path, <<~RUBY

                RSpec.configure do |config|
                  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
                end
              RUBY
            end
          end
        end
      end
    end
  end
end
