# frozen_string_literal: true

require_relative "rspec_helper"
require_relative "upstream_event"

# The parent sorts before its children and cannot be deleted first with
# referential checks enabled. MySQL stores the same UUIDs as text.
db = ActiveRecord::Base.connection
db.create_table(:alternate_events) { |table| table.string :payload }
uuid = db.adapter_name == "PostgreSQL" ? "uuid" : "char(36)"
db.execute("CREATE TABLE catalogs (id #{uuid} PRIMARY KEY)")
db.execute(<<~SQL)
  CREATE TABLE labels (
    catalog_id #{uuid} NOT NULL,
    locale varchar(2) NOT NULL,
    slot integer NOT NULL,
    PRIMARY KEY (locale, slot),
    FOREIGN KEY (catalog_id) REFERENCES catalogs(id)
  )
SQL

Rewindly::Rails.configuration.except_tables = { "rewindly_process_events" => { cached: true } }
RSpec.configure do |config|
  config.before(:suite) do
    Rewindly::Rails.setup { RewindlyProcessEvent.create!(id: 1, payload: "seed") }
  end
end

RSpec.describe RewindlyProcessEvent, "with related fixtures", type: :model do
  fixtures :catalogs, :labels

  it "commits changes to cached and new rows" do
    sql = "SELECT COUNT(*) FROM labels JOIN catalogs ON catalogs.id = labels.catalog_id"
    expect(UpstreamEvent.connection.select_value(sql)).to eq(2)
    described_class.find(1).update!(payload: "changed")
    described_class.create!(id: 2, payload: "extra")
    expect(UpstreamEvent.order(:id).pluck(:payload)).to eq(%w[changed extra])
  end
end

RSpec.describe RewindlyProcessEvent, "with different fixtures", type: :model do
  fixtures :alternate_events

  context_id = "2cbac7ad-5a3f-4520-a6e0-0ea6c6dfb071"

  before(:context) do
    connection = ActiveRecord::Base.connection
    connection.execute("INSERT INTO catalogs VALUES ('#{context_id}')")
    # Both key components appear in fixtures, but neither pair does.
    connection.execute("INSERT INTO labels VALUES ('#{context_id}', 'en', 2), ('#{context_id}', 'ja', 1)")
  end

  it "removes only fixture keys and keeps the restored seed across the switch" do
    connection = UpstreamEvent.connection
    expect(connection.select_values("SELECT payload FROM alternate_events")).to eq(["alternate"])
    expect(connection.select_values("SELECT id FROM catalogs")).to eq([context_id])
    expect(connection.select_rows("SELECT locale, slot FROM labels ORDER BY locale")).to eq([["en", 2], ["ja", 1]])
    expect(UpstreamEvent.pluck(:id, :payload)).to eq([[1, "seed"]])
    described_class.find(1).destroy!
    expect(UpstreamEvent.count).to eq(0)
  end

  it "restores the deleted seed after the switch" do
    expect(UpstreamEvent.pluck(:id, :payload)).to eq([[1, "seed"]])
  end
end

exit RSpec::Core::Runner.run([])
