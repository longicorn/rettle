# frozen_string_literal: true

require_relative 'test_helper'
require 'timeout'

class NetworkTest < Minitest::Test
  def test_worker_pool_round_robin_skips_full_receivers_and_waits
    %i[queue pipe].each do |type|
      pool = Rettle::Network::WorkerPool.new(type: type, queue_size: 1, workers: 2)
      first, second = pool.reader(0), pool.reader(1)
      pool.push(:a)
      pool.push(:b)
      assert_equal :a, first.pop
      pool.push(:c) # worker 1 is full, so worker 0 receives again
      started = Queue.new
      sender = Thread.new { started << true; pool.push(:d) }
      started.pop
      assert_equal :b, second.pop
      Timeout.timeout(2) { sender.value }
      assert_equal :c, first.pop
      assert_equal :d, second.pop
      pool.close
      assert_nil first.pop
      assert_nil second.pop
    ensure
      pool&.close_reader
      sender&.kill
      sender&.join
    end
  end

  def test_retired_worker_is_skipped_and_pending_work_is_not_silently_lost
    %i[queue pipe].each do |type|
      pool = Rettle::Network::WorkerPool.new(type: type, queue_size: 2, workers: 2)
      first, second = pool.reader(0), pool.reader(1)
      first.retire
      pool.push(:value)
      assert_equal :value, second.pop
      pool.push(:pending)
      assert_raises(Rettle::Network::ClosedChannelError) { second.retire }
      assert_raises(Rettle::Network::ClosedChannelError) { pool.push(:extra) }
    ensure
      pool&.close_reader
      pool&.close
    end
  end

  def test_cancellation_unblocks_a_sender_waiting_for_capacity
    %i[queue pipe].each do |type|
      pool = Rettle::Network::WorkerPool.new(type: type, queue_size: 1, workers: 1)
      pool.push(:first)
      started = Queue.new
      sender = Thread.new do
        started << true
        pool.push(:second)
      rescue Rettle::Network::ClosedChannelError
        :closed
      end
      started.pop
      pool.close_reader
      assert_equal :closed, Timeout.timeout(2) { sender.value }
    ensure
      pool&.close_reader
      pool&.close
      sender&.kill
      sender&.join
    end
  end

  def test_explicit_worker_waits_instead_of_falling_back
    %i[queue pipe].each do |type|
      pool = Rettle::Network::WorkerPool.new(type: type, queue_size: 1, workers: 2)
      first, second = pool.reader(0), pool.reader(1)
      pool.push(:first, worker: 0)
      started = Queue.new
      sender = Thread.new { started << true; pool.push(:next, worker: 0) }
      started.pop
      assert_equal :first, first.pop
      Timeout.timeout(2) { sender.value }
      assert_equal :next, first.pop
      pool.close
      assert_nil second.pop
    ensure
      pool&.close_reader
      pool&.close
      sender&.kill
      sender&.join
    end
  end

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
