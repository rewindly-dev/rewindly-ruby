# frozen_string_literal: true

require_relative 'lib/rewindly/version'

Gem::Specification.new do |spec|
  spec.name = 'rewindly'
  spec.version = Rewindly::VERSION
  spec.authors = ['Shu Masuda']
  spec.email = ['sheldon-shrimp@example.com']

  spec.summary = 'Ruby client for Rewindly database proxy'
  spec.description = 'Rewindly tracks table modifications during tests and cleans them up automatically, providing clean-state testing without transactions or manual cleanup.'
  spec.homepage = 'https://github.com/rewindly-dev/rewindly-ruby'
  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.1.0'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = 'https://github.com/rewindly-dev/rewindly-ruby'
  spec.metadata['changelog_uri'] = 'https://github.com/rewindly-dev/rewindly-ruby/blob/main/CHANGELOG.md'
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = Dir.chdir(__dir__) do
    `git ls-files -z`.split("\x0").reject do |f|
      (File.expand_path(f) == __FILE__) ||
        f.start_with?(*%w[bin/ test/ spec/ features/ example/ rails/ .git .github])
    end
  end
  spec.require_paths = ['lib']
end
