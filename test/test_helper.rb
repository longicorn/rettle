# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "rettle"

require "minitest/autorun"

class Minitest::Test
  def build_pipeline
    etl = Rettle.new
    yield etl
    etl
  end
end
