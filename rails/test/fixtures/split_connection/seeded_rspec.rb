# frozen_string_literal: true

require "rspec/core"
require_relative "database"
require "rewindly/rails/rspec"

def load_seeds
  Rewindly::Rails.setup do
    ActiveRecord::Base.connection.execute("INSERT INTO partition_seeds VALUES (1) ON CONFLICT DO NOTHING")
  end
end

load_seeds if ENV["EARLY_SETUP"]
Rewindly::Rails.start if ENV["EARLY_START"]

RSpec.configure do |config|
  config.add_setting :use_transactional_fixtures
  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
  config.before(:suite) { load_seeds unless ENV["EARLY_SETUP"] }
end

RSpec.describe "Seeded suite" do
  it("reads seeds", rewindly: ENV["TAGGED"] == "1") do
    expect(ActiveRecord::Base.connection.select_values("SELECT id FROM partition_seeds")).to eq([1])
  end
end

begin
  result = RSpec::Core::Runner.run([])
  abort "Rewindly resources leaked after suite" if Rewindly::Rails.session || Rewindly::Rails.daemon
  exit result
ensure
  # A regression must not leave a live daemon behind.
  Rewindly::Rails.stop if Rewindly::Rails.session || Rewindly::Rails.daemon
end
