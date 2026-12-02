# frozen_string_literal: true

require_relative 'test_helper'
require 'timeout'

class TransportOptionsTest < Minitest::Test
  def test_explicit_worker_routing_with_batching_and_both_transports
    %i[queue pipe].product([1, 3], [false, true]).each do |network, batch_size, whole|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) do |t|
          5.times { |i| t.send(i, worker: i % 2) }
        end
        e.task(:load, :sink, workers: 2) do |t|
          t.each_recv { |m| received << [m.raw, t.worker_index] }
        end
      end
      Timeout.timeout(5) do
        pipeline.run(network: network, batch_size: batch_size, batch_serialization: whole,
                     reporter: Rettle::Reporter::Base.new)
      end
      assert_equal (0...5).map { |i| [i, i % 2] }, 5.times.map { received.pop }.sort
    end
  end

  def test_same_worker_and_invalid_index
    observed = Queue.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source, workers: 2) { |t| t.send(t.worker_index, worker: :same) }
      e.task(:load, :sink, workers: 2) { |t| t.each_recv { |m| observed << [m.raw, t.worker_index] } }
    end
    Timeout.timeout(5) { pipeline.run(reporter: Rettle::Reporter::Base.new) }
    assert_equal [[0, 0], [1, 1]], 2.times.map { observed.pop }.sort
    invalid = build_pipeline do |e|
      e.task(:extract, :source) { |t| t.send(1, worker: 2) }
      e.task(:load, :sink, workers: 2) { |t| t.each_recv {} }
    end
    assert_raises(ArgumentError) do
      Timeout.timeout(5) { invalid.run(logger: Logger.new(File::NULL), reporter: Rettle::Reporter::Base.new) }
    end
  end

  def test_multiple_producers_and_workers_deliver_all_values
    %i[queue pipe].product([1, 3]).each do |network, batch_size|
      received = Queue.new
      counter = Queue.new
      2.times { |i| counter << i }
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, workers: 2) do |t|
          producer = counter.pop
          20.times { |i| t.send([producer, i]) }
        end
        e.task(:load, :sink, workers: 2) { |t| t.each_recv { |m| received << m.raw } }
      end
      Timeout.timeout(5) do
        pipeline.run(network: network, queue_size: 1, batch_size: batch_size,
                     reporter: Rettle::Reporter::Base.new)
      end
      assert_equal (0...2).flat_map { |p| (0...20).map { |i| [p, i] } }.sort,
                   40.times.map { received.pop }.sort
      assert received.empty?
    end
  end

  def test_none_whole_batches_deliver_all_items_to_each_target
    [1, 2, 10].each do |batch_size|
      gates = { a: Queue.new, b: Queue.new }
      values = Array.new(5) { |i| { index: i } }
      received = { a: [], b: [] }
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, to: [:a, :b]) do |t|
          values.each { |value| t.send(value) }
          gates.each_value { |gate| gate << true }
        end
        %i[a b].each do |name|
          e.task(:load, name, to: []) do |t|
            gates.fetch(name).pop
            t.each_recv { |message| received.fetch(name) << message.raw }
          end
        end
      end
      Timeout.timeout(5) do
        pipeline.run(serializer: :none, batch_size: batch_size, batch_serialization: true,
                     reporter: Rettle::Reporter::Base.new)
      end
      received.each_value do |items|
        assert_equal [0, 1, 2, 3, 4], items.map { |item| item[:index] }
        items.each_with_index { |item, index| assert_same values[index], item }
      end
    end
  end

  def test_whole_batch_serialization_and_partial_flush
    %i[queue pipe].product(%i[marshal json]).each do |network, serializer|
      results = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) do |t|
          first = { 'items' => [] }
          t.send(first, metadata: { 'tag' => 'ok' })
          first['items'] << 1
          t.send({ 'items' => [2] })
          t.send({ 'items' => [3] })
        end
        e.task(:load, :sink) { |t| t.each_recv { |m| results << [m.raw, m.from, m.metadata] } }
      end
      Timeout.timeout(5) { pipeline.run(network: network, serializer: serializer, batch_size: 2, batch_serialization: true, reporter: Rettle::Reporter::Base.new) }
      assert_equal [[{ 'items' => [1] }, 'source', { 'tag' => 'ok' }],
                    [{ 'items' => [2] }, 'source', {}], [{ 'items' => [3] }, 'source', {}]], 3.times.map { results.pop }
    end
  end

  def test_whole_batch_fan_out_is_independent
    %i[queue pipe].each do |network|
      changed = Queue.new
      observed = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, to: [:a, :b]) { |t| t.send({ 'items' => [] }) }
        e.task(:load, :a, to: []) { |t| t.each_recv { |m| m['items'] << 1; changed << true } }
        e.task(:load, :b, to: []) { |t| t.each_recv { |m| changed.pop; observed << m['items'] } }
      end
      Timeout.timeout(5) { pipeline.run(network: network, batch_size: 2, batch_serialization: true, reporter: Rettle::Reporter::Base.new) }
      assert_equal [], observed.pop
    end
  end

  def test_none_shares_payload_and_supports_unserializable_objects
    [1, 2].each do |batch_size|
      release = Queue.new
      observed = Queue.new
      value = { items: [], callable: -> { :ok } }
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, to: [:a, :b]) do |t|
          batch_size.times { t.send(value) }
          value[:items] << :changed
          2.times { release << true }
        end
        %i[a b].each do |name|
          e.task(:load, name, to: []) do |t|
            t.each_recv { |m| release.pop; observed << [m.raw, m.from]; break }
          end
        end
      end
      Timeout.timeout(5) { pipeline.run(serializer: :none, batch_size: batch_size, reporter: Rettle::Reporter::Base.new) }
      2.times do
        payload, from = observed.pop
        assert_same value, payload
        assert_equal [:changed], payload[:items]
        assert_equal :ok, payload[:callable].call
        assert_equal 'source', from
      end
    end
  end

  def test_serializer_type_compatibility
    %i[marshal json].each do |serializer|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| t.send({ name: :alice }) }
        e.task(:load, :sink) { |t| t.each_recv { |m| received << m.raw } }
      end
      Timeout.timeout(5) { pipeline.run(serializer: serializer, reporter: Rettle::Reporter::Base.new) }
      assert_equal(serializer == :marshal ? { name: :alice } : { 'name' => 'alice' }, received.pop)
    end
  end

  def test_batch_snapshot_and_partial_flush
    %i[queue pipe].product(%i[marshal json]).each do |network, serializer|
      results = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) do |t|
          3.times do |i|
            value = { 'items' => [i] }
            t.send(value, metadata: { 'label' => 'test' })
            value['items'] << 99
          end
        end
        e.task(:load, :sink) do |t|
          t.each_recv { |m| results << [m.raw, m.from, m.metadata] }
        end
      end
      Timeout.timeout(5) { pipeline.run(network: network, serializer: serializer, batch_size: 2, reporter: Rettle::Reporter::Base.new) }
      assert_equal (0..2).map { |i| [{ 'items' => [i] }, 'source', { 'label' => 'test' }] }, 3.times.map { results.pop }
    end
  end

  def test_worker_fan_in_and_targeted_fan_out
    %i[queue pipe].product([false, true]).each do |network, whole|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, workers: 3, to: [:a, :b]) do |t|
          5.times { |i| t.send({ "value" => i }, to: :a) }
          t.send({ "value" => 10 }, to: :b)
        end
        e.task(:load, :a, to: []) { |t| t.each_recv { |m| received << [:a, m.raw] } }
        e.task(:load, :b, to: []) { |t| t.each_recv { |m| received << [:b, m.raw] } }
      end
      Timeout.timeout(5) { pipeline.run(network: network, batch_size: 4, batch_serialization: whole, reporter: Rettle::Reporter::Base.new) }
      items = 18.times.map { received.pop }
      assert_equal 15, items.count { |target, _| target == :a }
      assert_equal 3, items.count { |target, value| target == :b && value == { "value" => 10 } }
    end
  end

  def test_failure_discards_unflushed_batch
    %i[queue pipe].product([false, true]).each do |network, whole|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| t.send(1); raise 'failure' }
        e.task(:load, :sink) { |t| t.each_recv { |m| received << m.raw } }
      end
      assert_raises(RuntimeError) do
        Timeout.timeout(5) { pipeline.run(network: network, batch_size: 10, batch_serialization: whole, logger: Logger.new(File::NULL), reporter: Rettle::Reporter::Base.new) }
      end
      assert received.empty?
    end
  end

  def test_invalid_options
    pipeline = build_pipeline { |e| e.task(:extract, :source) {} }
    assert_raises(ArgumentError) { pipeline.run(batch_size: 0) }
    assert_raises(ArgumentError) { pipeline.run(serializer: :unknown) }
    assert_raises(ArgumentError) { pipeline.run(serializer: :none, network: :pipe) }
    assert_raises(ArgumentError) { pipeline.run(batch_serialization: :yes) }
  end
end
