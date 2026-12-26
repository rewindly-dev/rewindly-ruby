# frozen_string_literal: true

require 'rubygems/package'
require_relative 'core'

module Build
  ROOT = File.expand_path('..', __dir__)
  BINARY = 'lib/rewindly/bin/rewindlyd'

  module_function

  def package(output)
    FileUtils.mkdir_p(output)
    Dir.chdir(ROOT) do
      spec = Gem::Specification.load('rewindly.gemspec')
      build(spec, output)
      Core::PLATFORMS.each_key { |platform| bundle_daemon(spec.dup, platform, output) }
    end
  end

  def bundle_daemon(spec, platform, output)
    Dir.mktmpdir do |dir|
      spec.files.each do |file|
        destination = File.join(dir, file)
        FileUtils.mkdir_p(File.dirname(destination))
        FileUtils.cp(file, destination)
      end
      Core.install(platform, File.join(dir, BINARY))
      spec.platform = Gem::Platform.new(platform)
      spec.files += [BINARY]
      Dir.chdir(dir) { build(spec, output) }
    end
  end

  def build(spec, output)
    Gem::Package.build(spec, false, false, File.join(output, spec.file_name))
  end
end

Build.package(File.expand_path(ARGV.fetch(0, 'pkg')))
