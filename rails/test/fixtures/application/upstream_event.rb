# frozen_string_literal: true

# Observe committed rows independently of the connection under test.
class UpstreamEvent < ActiveRecord::Base
  self.table_name = "rewindly_process_events"
  establish_connection JSON.parse(ENV.fetch("TEST_DATABASE_JSON")).except("socket")
end
