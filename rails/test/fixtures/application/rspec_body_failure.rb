# frozen_string_literal: true

require_relative "rspec_helper"
require_relative "upstream_event"

RSpec.describe RewindlyProcessEvent, :rewindly, type: :model do
  it "raises after a visible commit" do
    described_class.create!(payload: "temporary")
    expect(UpstreamEvent.pluck(:payload)).to eq(["temporary"])
    raise "intentional failure after commit"
  end

  it "starts with a clean database" do
    expect(UpstreamEvent.count).to eq(0)
  end
end

exit RSpec::Core::Runner.run([])
