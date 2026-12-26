# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"

class InstallGeneratorTest < Minitest::Test
  GENERATE = <<~RUBY
    require "rails/generators"
    require "rewindly/rails/generators/install_generator"
    root = Pathname.new(ARGV.fetch(0))
    Rails.define_singleton_method(:root) { root }
    2.times do
      Rewindly::Rails::Generators::InstallGenerator.new([], {}, destination_root: root.to_s).invoke_all
    end
  RUBY

  def test_initializer_applies_debug_only_in_test
    generate("test/test_helper.rb", "require 'rails/test_help'\n") do |_helper, path|
      File.write(path, File.read(path).sub("# config.log_level", "config.log_level"))
      verify = <<~RUBY
        require "rails"
        Rails.env = "development"
        load ARGV.first
        require "rewindly/rails"
        Rails.env = "test"
        load ARGV.first
        abort unless Rewindly::Rails.configuration.effective_log_level == "debug"
      RUBY
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", verify, path)
      assert status.success?, output
    end
  end

  def test_minitest_install_adds_mode_aware_transactions_with_double_quoted_require
    helper = <<~RUBY
      require "rails/test_help"
      class ActiveSupport::TestCase
        fixtures :all
      end
    RUBY
    generate("test/test_helper.rb", helper) do |result|
      assert_equal 1, result.scan("require 'rewindly/rails/minitest'").size
      assert_equal 1, result.scan("self.use_transactional_tests = Rewindly::Rails.transactional_tests?").size
      assert_includes result, "fixtures :all"
    end
  end

  def test_minitest_install_updates_existing_transaction_setting_without_duplicate_require
    helper = <<~RUBY
      require 'rails/test_help'
      require "rewindly/rails/minitest"
      class ActiveSupport::TestCase
        self.use_transactional_tests = false
      end
    RUBY
    generate("test/test_helper.rb", helper) do |result|
      assert_equal 1, result.scan(%r{require ["']rewindly/rails/minitest["']}).size
      assert_equal 1, result.scan("self.use_transactional_tests = Rewindly::Rails.transactional_tests?").size
      refute_includes result, "self.use_transactional_tests = false"
    end
  end

  def test_rspec_install_updates_transaction_setting_and_is_idempotent
    helper = <<~RUBY
      require "rspec/rails"
      RSpec.configure do |config|
        config.use_transactional_fixtures = true
      end
    RUBY
    generate("spec/rails_helper.rb", helper) do |result|
      assert_equal 1, result.scan("require 'rewindly/rails/rspec'").size
      assert_equal 1, result.scan("config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?").size
    end
  end

  def test_rspec_install_adds_transaction_setting_if_missing
    generate("spec/rails_helper.rb", "require 'rspec/rails'\n") do |result|
      assert_equal 1, result.scan("config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?").size
    end
  end

  private

  def generate(path, helper)
    Dir.mktmpdir("rewindly-install") do |directory|
      absolute_path = File.join(directory, path)
      FileUtils.mkdir_p(File.dirname(absolute_path))
      File.write(absolute_path, helper)
      output, status = Open3.capture2e(RbConfig.ruby, "-Ilib", "-e", GENERATE, directory)
      assert status.success?, output
      yield File.read(absolute_path), File.join(directory, "config/initializers/rewindly.rb")
    end
  end
end
