# frozen_string_literal: true

require "minitest/autorun"
require_relative "database"
require "rewindly/rails/minitest"

class Item < ActiveRecord::Base
  self.table_name = "other.items"
end

class Parent < ActiveRecord::Base
  self.table_name = "public.parents"
end

module ActiveSupport
  class TestCase
    self.use_transactional_tests = false
    if respond_to?(:fixture_paths=)
      self.fixture_paths = [__dir__]
    else
      self.fixture_path = __dir__
    end
    fixtures :parents, :items
  end
end

class SchemaTest < ActiveSupport::TestCase
  test "cascade from a visible parent restores the child in another schema" do
    assert_equal [1], Parent.pluck(:id)
    assert_equal [1], Item.pluck(:id)
    Parent.delete_all
    assert_empty Item.pluck(:id)
  end

  test "unqualified writes cannot restore a hidden table" do
    Item.delete_all
    Rewindly::Rails::FixtureLifecycle.restore!(["items"])
    assert_empty Item.pluck(:id)
  end

  2.times do |index|
    test "restore qualified fixture #{index}" do
      assert_equal [[1, "original"]], Item.pluck(:id, :name)
      Item.delete_all
      Item.create!(id: 2, name: "temporary")
    end
  end
end
