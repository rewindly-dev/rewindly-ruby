# frozen_string_literal: true

require_relative "rspec_helper"
require_relative "upstream_event"

fixture_loads = 0
# SQL notification names vary by adapter and Rails version.
counter = Module.new do
  define_method(:insert_fixtures_set) do |rows, *args|
    fixture_loads += 1 unless rows.empty?
    super(rows, *args)
  end
end
ActiveRecord::Base.connection.class.prepend(counter)

RSpec.describe RewindlyProcessEvent, "alternate fixtures", type: :model do
  set_fixture_class alternate_events: RewindlyProcessEvent
  fixtures :alternate_events

  it "uses its own mapping" do
    expect(alternate_events(:alternate).payload).to eq("alternate")
    expect(fixture_loads).to eq(1)
    described_class.create!(payload: "temporary")
  end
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

RSpec.describe RewindlyProcessEvent, "with fixtures", :rewindly, type: :model do
  fixtures :rewindly_process_events

  2.times do |index|
    it "loads the fixture and commits a write #{index}" do
      port = ActiveRecord::Base.connection_db_config.configuration_hash.fetch(:port)
      expect(port).to eq(Integer(ENV.fetch("PROXY_PORT")))
      prior_loads = ENV["REWINDLY_TEST_MODE"] == "proxy" ? 0 : 1
      expected_loads = ENV["PRELOAD"] == "1" ? 1 : index + 1
      expect(fixture_loads).to eq(prior_loads + expected_loads)
      original = rewindly_process_events(:original)
      expect(original.payload).to eq("original")
      described_class.create!(payload: "temporary")
      expect(described_class.count).to eq(2)
      if index.zero?
        original.update!(payload: "changed")
        expect(UpstreamEvent.order(:id).pluck(:payload)).to eq(%w[changed temporary])
      else
        original.destroy!
        expect(UpstreamEvent.pluck(:payload)).to eq(["temporary"])
      end
    end
  end
end

result = RSpec::Core::Runner.run([])
abort "Rewindly resources leaked after suite" if Rewindly::Rails.session || Rewindly::Rails.daemon
exit result
