# frozen_string_literal: true

require 'simplecov'
SimpleCov.start do
  cover 'lib/**/*.rb'
  skip 'lib/rewindly/version.rb'
  coverage :line, minimum: 90
  coverage :branch, minimum: 80 do
    ignore :implicit_else
  end
end

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'rewindly'
require 'minitest/autorun'
require 'minitest/mock'
