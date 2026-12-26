# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'

module Core
  REPOSITORY = 'rewindly-dev/rewindly-core'
  MANIFEST = JSON.parse(File.read(File.expand_path('../rewindly-core.json', __dir__)))
  TAG = "v#{MANIFEST.fetch('version')}".freeze
  PLATFORMS = {
    'aarch64-linux-gnu' => 'rewindlyd-linux-aarch64',
    'arm64-darwin' => 'rewindlyd-darwin-aarch64',
    'x86_64-linux-gnu' => 'rewindlyd-linux-x86_64'
  }.freeze

  module_function

  def install(platform, destination)
    asset = PLATFORMS.fetch(platform)
    expected = MANIFEST.fetch('sha512').fetch(asset)
    FileUtils.mkdir_p(File.dirname(destination))
    Dir.mktmpdir('core-', File.dirname(destination)) do |dir|
      path = File.join(dir, asset)
      download(asset, path)
      raise "SHA-512 mismatch for #{asset} (#{TAG})" unless Digest::SHA512.file(path).hexdigest == expected

      File.chmod(0o755, path)
      File.rename(path, destination)
    end
  end

  def download(asset, path)
    directory = ENV.fetch('REWINDLY_CORE_DIR', nil)
    return FileUtils.cp(File.join(directory, asset), path) if directory

    url = "https://github.com/#{REPOSITORY}/releases/download/#{TAG}/#{asset}"
    system('curl', '-qfsSL', '--proto', '=https', '--retry', '3', '-o', path, url, exception: true)
  end
end

Core.install(*ARGV) if $PROGRAM_NAME == __FILE__
