# frozen_string_literal: true

require_relative "rspec_helper"

class AlternateEvent < ActiveRecord::Base
end

ActiveRecord::Base.connection.create_table(:alternate_events) { |table| table.string :payload }

# The context writes to a table outside this group's own fixture set. Rails
# itself replaces the contents of tables declared by the current group.
module FixtureOrder
  CASES = [nil, :alternate_events, :rewindly_process_events].product(
    [false, true], %i[none insert update delete]
  ).freeze

  def self.mutate(model, fixture, action)
    case action
    when :insert then model.create!(id: 51, payload: "extra")
    when :update, :delete
      row = fixture ? model.first! : model.create!(id: 51, payload: "temporary")
      action == :update ? row.update!(payload: "changed") : row.destroy!
    end
  end

  def self.sequence(*groups)
    RSpec.describe groups.inspect do
      before(:context) do
        Rewindly::Rails::FixtureLifecycle.reset!
        AlternateEvent.delete_all
        RewindlyProcessEvent.delete_all
      end

      groups.each do |fixture, context, action|
        describe "#{fixture || 'empty'} context=#{context} #{action}", type: :model do
          include_examples "fixture group", fixture, context, action
        end
      end
    end
  end
end

RSpec.shared_examples "fixture group" do |fixture, context, action|
  fixtures fixture if fixture
  model = fixture == :alternate_events ? AlternateEvent : RewindlyProcessEvent
  other = model == AlternateEvent ? RewindlyProcessEvent : AlternateEvent
  context_model = fixture ? other : RewindlyProcessEvent
  expected = { nil => [], alternate_events: ["alternate"], rewindly_process_events: ["original"] }.fetch(fixture)

  if context
    before(:context) { context_model.create!(id: 50, payload: "context") }
    after(:context) { context_model.where(id: 50).delete_all }
  end

  it "sees its own rows" do
    expect(context_model.find(50).payload).to eq("context") if context
    expect(other.where.not(id: 50)).to be_empty
    expect(model.where.not(id: 50).pluck(:payload)).to eq(expected)
    FixtureOrder.mutate(model, fixture, action)
  end

  after(:context) do
    expect(model.where.not(id: 50).pluck(:payload)).to eq(expected)
  end
end

FixtureOrder::CASES.each { |group| FixtureOrder.sequence(group) }
FixtureOrder::CASES.product(FixtureOrder::CASES) { |pair| FixtureOrder.sequence(*pair) }
exit RSpec::Core::Runner.run([])
