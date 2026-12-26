# frozen_string_literal: true

require_relative "boot"
require "rspec/rails"
require "rewindly/rails/rspec"

RSpec.configure do |config|
  config.use_transactional_fixtures = Rewindly::Rails.transactional_tests?
  config.fixture_paths = [__dir__]
end

RSpec.describe RewindlyProcessEvent, type: :model do
  2.times do |index|
    it "cleans committed writes without fixtures #{index}" do
      expect(described_class.count).to eq(0)
      described_class.create!(payload: "temporary")
      expect(described_class.count).to eq(1)
    end
  end
end

RSpec.describe RewindlyProcessEvent, "with fixtures", type: :model do
  fixtures :rewindly_process_events

  2.times do |index|
    it "loads the fixture and commits a write #{index}" do
      port = ActiveRecord::Base.connection_db_config.configuration_hash.fetch(:port)
      expect(port).to eq(Integer(ENV.fetch("PROXY_PORT")))
      expect(rewindly_process_events(:original).payload).to eq("original")
      described_class.create!(payload: "temporary")
      expect(described_class.count).to eq(2)
    end
  end
end

exit RSpec::Core::Runner.run([])
