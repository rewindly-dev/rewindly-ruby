# frozen_string_literal: true

# Rewindly is a Ruby client for the Rewindly database proxy.
#
# Rewindly tracks table modifications during tests and cleans them up
# automatically, providing clean-state testing without transactions or
# manual cleanup.
#
# @example Basic usage with RSpec
#   RSpec.configure do |config|
#     session = nil
#
#     config.before(:suite) do
#       session = Rewindly::Session.new(
#         upstream: "127.0.0.1:3306",
#         database: "myapp_test"
#       ).create
#
#       # Configure ActiveRecord to use proxy
#       ActiveRecord::Base.establish_connection(session.connection_options)
#     end
#
#     config.after(:suite) do
#       session&.close
#     end
#
#     config.around(:each) do |example|
#       session.with_test(example.full_description) do
#         example.run
#       end
#     end
#   end
#
module Rewindly
  class Error < StandardError; end
end

require_relative 'rewindly/version'
require_relative 'rewindly/proxy'
require_relative 'rewindly/session'
require_relative 'rewindly/sqlite_session'
require_relative 'rewindly/daemon'
