# frozen_string_literal: true

require_relative 'test_helper'
require 'timeout'

class TransportOptionsTest < Minitest::Test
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
    %i[queue pipe].each do |network|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, workers: 3, to: [:a, :b]) do |t|
          5.times { |i| t.send({ "value" => i }, to: :a) }
          t.send({ "value" => 10 }, to: :b)
        end
        e.task(:load, :a, to: []) { |t| t.each_recv { |m| received << [:a, m.raw] } }
        e.task(:load, :b, to: []) { |t| t.each_recv { |m| received << [:b, m.raw] } }
      end
      Timeout.timeout(5) { pipeline.run(network: network, batch_size: 4, reporter: Rettle::Reporter::Base.new) }
      items = 18.times.map { received.pop }
      assert_equal 15, items.count { |target, _| target == :a }
      assert_equal 3, items.count { |target, value| target == :b && value == { "value" => 10 } }
    end
  end

  def test_failure_discards_unflushed_batch
    %i[queue pipe].each do |network|
      received = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| t.send(1); raise 'failure' }
        e.task(:load, :sink) { |t| t.each_recv { |m| received << m.raw } }
      end
      assert_raises(RuntimeError) do
        Timeout.timeout(5) { pipeline.run(network: network, batch_size: 10, logger: Logger.new(File::NULL), reporter: Rettle::Reporter::Base.new) }
      end
      assert received.empty?
    end
  end

  def test_invalid_options
    pipeline = build_pipeline { |e| e.task(:extract, :source) {} }
    assert_raises(ArgumentError) { pipeline.run(batch_size: 0) }
    assert_raises(ArgumentError) { pipeline.run(serializer: :unknown) }
    assert_raises(ArgumentError) { pipeline.run(serializer: :none, network: :pipe) }
  end
end
