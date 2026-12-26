# frozen_string_literal: true

require 'test_helper'
require_relative '../script/core'

class CoreReleaseTest < Minitest::Test
  def test_manifest_covers_every_packaged_platform
    assert_match(/\Av\d+\.\d+\.\d+\z/, Core::TAG)
    assert_equal Core::PLATFORMS.values.sort, Core::MANIFEST.fetch('sha512').keys.sort
    Core::MANIFEST.fetch('sha512').each_value { |digest| assert_match(/\A[0-9a-f]{128}\z/, digest) }
  end

  def test_bad_download_does_not_replace_existing_daemon
    Dir.mktmpdir do |dir|
      destination = File.join(dir, 'rewindlyd')
      File.write(destination, 'previous')
      Core.stub(:download, ->(_asset, path) { File.write(path, 'incomplete') }) do
        error = assert_raises(RuntimeError) { Core.install('arm64-darwin', destination) }
        assert_match(/SHA-512 mismatch/, error.message)
      end
      assert_equal 'previous', File.read(destination)
      assert_equal ['rewindlyd'], Dir.children(dir)
    end
  end
end
