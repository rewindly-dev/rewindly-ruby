# frozen_string_literal: true

require_relative "boot"
require "rails/test_help"
require "rewindly/rails/minitest"
require "timeout"

ActiveSupport::TestCase.use_transactional_tests = Rewindly::Rails.transactional_tests?

class ParallelTest < ActiveSupport::TestCase
  parallelize(workers: 2, with: :processes, threshold: 0)

  class << self
    attr_reader :worker
  end

  parallelize_setup do |worker|
    @worker = worker
  end

  parallelize_teardown do |worker|
    next if worker.nil?

    uri = URI("http://#{ENV.fetch('HTTP_ADDR')}/sessions/#{Integer(ENV.fetch('PROXY_PORT')) + worker}")
    state = [Process.pid, Rewindly::Rails.session.nil?, Net::HTTP.get_response(uri).code]
    File.write(Rails.root.join("teardown-#{worker}"), JSON.generate(state))
  end

  2.times do |index|
    test "concurrent committed write #{index}" do
      worker = self.class.worker
      port = Integer(ENV.fetch("PROXY_PORT")) + worker
      assert_equal worker, Rewindly::Rails.configuration.worker_id
      assert_equal port, Rewindly::Rails.session.proxy_port
      assert_equal port, ActiveRecord::Base.connection_db_config.configuration_hash.fetch(:port)
      assert_equal "#{ENV.fetch('DATABASE_PREFIX')}_#{worker}", ActiveRecord::Base.connection_db_config.database
      RewindlyProcessEvent.create!(payload: worker.to_s)
      File.write(Rails.root.join("ready-#{worker}"), Process.pid)
      Timeout.timeout(10) { sleep 0.01 until Rails.root.join("ready-#{1 - worker}").exist? }
      assert_equal [worker.to_s], RewindlyProcessEvent.pluck(:payload)
    end
  end
end
