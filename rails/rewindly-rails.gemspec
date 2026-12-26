# frozen_string_literal: true

require_relative "lib/rewindly/rails/version"

Gem::Specification.new do |spec|
  spec.name = "rewindly-rails"
  spec.version = Rewindly::Rails::VERSION
  spec.authors = ["Shu Masuda"]
  spec.email = ["sheldon-shrimp@example.com"]

  spec.summary = "Rails integration for Rewindly database proxy"
  spec.description = "Automatic test hooks and configuration for using Rewindly with Rails, RSpec, and Minitest."
  spec.homepage = "https://github.com/rewindly-dev/rewindly-ruby/tree/main/rails"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.1.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.chdir(__dir__) { Dir.glob(%w[CHANGELOG.md LICENSE README.md docs/*.md exe/* lib/**/*.rb]) }
  spec.bindir = "exe"
  spec.executables = ["rewindly-test"]
  spec.require_paths = ["lib"]

  spec.add_dependency "activerecord", ">= 7.0"
  spec.add_dependency "railties", ">= 7.0"
  spec.add_dependency "rewindly", "~> 0.1"
end
