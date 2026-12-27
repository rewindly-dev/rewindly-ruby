# frozen_string_literal: true

require "rspec/autorun"
require_relative "database"
require "rewindly/rails/rspec"

RSpec.describe "Default mode" do
  2.times do |index|
    it "cleans up committed write #{index}" do
      db = ActiveRecord::Base.connection
      expect(db.select_value("SELECT COUNT(*) FROM partition_events")).to eq(0)
      db.execute("INSERT INTO partition_events (payload) VALUES ('rspec')")
    end
  end
end
