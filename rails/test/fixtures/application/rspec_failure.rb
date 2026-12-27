# frozen_string_literal: true

require_relative "rspec_helper"

class KeylessEvent < ActiveRecord::Base
end

ActiveRecord::Base.connection.create_table(:keyless_events, id: false) { |table| table.string :payload }

RSpec.describe RewindlyProcessEvent, type: :model do
  it("establishes an empty baseline") { expect(described_class.count).to eq(0) }
end

RSpec.describe KeylessEvent, type: :model do
  fixtures :keyless_events, :rewindly_process_events

  it("rejects the invalid fixture set") { raise "fixture setup should have failed" }
end

RSpec.describe RewindlyProcessEvent, "without fixtures after failed setup", type: :model do
  it "does not see any rows from the rejected set" do
    expect(described_class.count).to eq(0)
    expect(KeylessEvent.count).to eq(0)
  end
end

RSpec.describe RewindlyProcessEvent, "after failed setup", type: :model do
  fixtures :rewindly_process_events

  it "loads the next set on the first attempt" do
    rewindly_process_events(:original).destroy!
  end

  it "restores the new baseline" do
    expect(rewindly_process_events(:original).payload).to eq("original")
  end
end

exit RSpec::Core::Runner.run([])
