# frozen_string_literal: true

require_relative "test_helper"

class TestMessage < Minitest::Test
  def test_delegation_metadata_and_marshal_round_trip
    payload = { from: "payload", value: 42 }
    message = Rettle::Message.new(payload, from: :source, metadata: { trace: 1 })
    restored = Marshal.load(Marshal.dump(message))

    assert_equal 42, restored[:value]
    assert_equal "source", restored.from
    assert_equal "payload", restored.raw[:from]
    assert_equal "source", restored.origin
    assert_equal ["source"], restored.hops
    assert_equal({ trace: 1 }, restored.metadata)
    assert_equal message.timestamp, restored.timestamp
  end
end
