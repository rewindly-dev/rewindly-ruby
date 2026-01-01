# frozen_string_literal: true

require "bundler/setup"
require "active_record"
require "rails"

expected_minor = ENV.fetch("RAILS_VERSION").split(".").first(2)
%w[activerecord railties].each do |name|
  version = Gem.loaded_specs.fetch(name).version
  unless version.segments.first(2).map(&:to_s) == expected_minor
    abort "#{name} #{version} does not match RAILS_VERSION=#{ENV.fetch('RAILS_VERSION')}"
  end

  puts "#{name}: #{version}"
end
puts "rewindly: #{Gem.loaded_specs.fetch('rewindly').full_gem_path}"
