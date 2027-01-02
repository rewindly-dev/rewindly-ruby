# frozen_string_literal: true

require_relative "mixed"
require "timeout"

class MixedTest
  parallelize(workers: 2, with: :processes, threshold: 0)

  def self.plain_first?
    false
  end

  parallelize_setup do |worker|
    db = JSON.parse(ENV.fetch("TEST_DATABASE_JSON")).except("socket")
    UpstreamEvent.establish_connection(db.merge("database" => "#{db.fetch('database')}_#{worker}"))
  end

  setup do
    worker = Rewindly::Rails.configuration.worker_id
    File.write(Rails.root.join("ready-#{worker}"), Process.pid)
    Timeout.timeout(10) { sleep 0.01 until Rails.root.join("ready-#{1 - worker}").exist? }
  end
end
