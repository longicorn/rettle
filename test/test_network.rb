# frozen_string_literal: true

require_relative 'test_helper'
require 'timeout'

class NetworkTest < Minitest::Test
  def test_transports_drain_and_reject_nil
    [:queue, :pipe].each do |type|
      channel = Rettle::Network.new(type: type)
      assert_raises(ArgumentError) { channel.write(nil) }
      channel.write(false)
      channel.write({a: 1})
      channel.close
      assert_equal false, channel.read
      assert_equal({a: 1}, channel.read)
      assert_nil channel.read
      assert_nil channel.read
      assert channel.instance_variable_get(:@channel)[0].closed? if type == :pipe
    end
  end

  def test_queue_reader_cancellation_discards_buffer_and_rejects_writes
    channel = Rettle::Network.new(type: :queue, queue_size: 2)
    channel.write(1)
    channel.write(2)
    channel.close_reader
    assert_raises(Rettle::Network::CancelledError) { channel.read }
    assert_raises(Rettle::Network::ClosedChannelError) { channel.write(3) }
  end

  def test_reader_cancellation_unblocks_waiting_readers
    [:queue, :pipe].each do |type|
      channel = Rettle::Network.new(type: type)
      started = Queue.new
      reader = Thread.new { started << true; channel.read rescue Rettle::Network::CancelledError }
      started.pop
      channel.close_reader
      assert_equal Rettle::Network::CancelledError, Timeout.timeout(2) { reader.value }
      channel.close
    ensure
      reader&.kill
      reader&.join
      channel&.close
      channel&.close_reader
    end
  end

  def test_network_errors_share_rettle_error_hierarchy
    assert_operator Rettle::Network::ProtocolError, :<, Rettle::Error
    assert_operator Rettle::Network::ClosedChannelError, :<, Rettle::Error
    assert_operator Rettle::UndefinedError, :<, Rettle::Error
    assert_same Rettle::UndefinedError, Rettle::TaskExtract::UndefinedError
  end

  def test_invalid_transport
    assert_raises(ArgumentError) { Rettle::Network.new(type: :invalid) }
  end

  def test_truncated_frame
    channel = Rettle::Network.new(type: :pipe)
    reader, writer = channel.instance_variable_get(:@channel)
    writer.write([10].pack('N') + '12')
    writer.close
    assert_raises(Rettle::Network::ProtocolError) { channel.read }
    assert reader.closed?
  ensure
    reader&.close unless reader&.closed?
  end

  def test_invalid_marshaled_regexp_closes_reader
    channel = Rettle::Network.new(type: :pipe)
    reader, writer = channel.instance_variable_get(:@channel)
    payload = "\x04\x08/\x08(?+\x00".b
    writer.write([payload.bytesize].pack('N') + payload)
    writer.close
    assert_raises(Rettle::Network::ProtocolError) { channel.read }
    assert reader.closed?
  ensure
    writer&.close unless writer&.closed?
    reader&.close unless reader&.closed?
  end

  def test_partial_binary_header
    channel = Rettle::Network.new(type: :pipe)
    reader, writer = channel.instance_variable_get(:@channel)
    writer.write("\x00\x01")
    writer.close
    assert_raises(Rettle::Network::ProtocolError) { channel.read }
    assert reader.closed?
  end

  def test_writes_after_close_raise_closed_channel_error
    [:queue, :pipe].each do |type|
      channel = Rettle::Network.new(type: type)
      channel.close
      assert_raises(Rettle::Network::ClosedChannelError) { channel.write(1) }
      channel.close_reader
    end
  end

  def test_broken_pipe
    channel = Rettle::Network.new(type: :pipe)
    reader, = channel.instance_variable_get(:@channel)
    reader.close
    assert_raises(Rettle::Network::ClosedChannelError) { channel.write('x') }
  ensure
    channel&.close
  end
end
