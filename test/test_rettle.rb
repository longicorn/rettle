# frozen_string_literal: true
require 'test_helper'
require 'timeout'
require 'tmpdir'

class TestRettle < Minitest::Test
  def test_pipeline_and_role_isolation
    pipeline = build_pipeline do |etl|
      etl.task(:extract, 'extract') do |task|
        refute_respond_to task, :export
        task.send('item')
      end
      etl.task(:load, 'load') { |task| task.each_recv { |item| task.emit(item.raw) } }
    end
    Timeout.timeout(3) { pipeline.run }
    assert_equal ['item'], pipeline.results
  end

  def test_params_and_results_with_both_transports
    [:queue, :pipe].each do |transport|
      params = { values: [1, 2] }
      pipeline = build_pipeline do |etl|
        etl.task(:extract, 'source', params: params) do |task|
          300.times { |i| task.emit(i) }
          task.emit(nil)
          task.emit(task.params)
        end
      end
      Timeout.timeout(5) { pipeline.run(network: transport) }
      assert_equal [1, 2], params[:values]
      assert_equal (0...300).to_a + [nil, { values: [1, 2] }], pipeline.results
    end
  end

  def test_failure_propagates_and_stops_blocked_tasks
    pipeline = build_pipeline do |etl|
      etl.task(:extract, 'failure') { raise 'failure' }
      etl.task(:load, 'blocked') { |task| task.each_recv {} }
    end
    error = assert_raises(RuntimeError) { Timeout.timeout(3) { pipeline.run } }
    assert_equal 'failure', error.message
  end

  def test_encoding_and_default_exporter
    pipeline = build_pipeline do |etl|
      etl.task(:load, 'load') do |task|
        Dir.mktmpdir do |dir|
          path = File.join(dir, 'text')
          File.write(path, 'hello')
          task.encoding!(path, encoding: 'UTF-16LE')
          assert_equal 'hello'.encode('UTF-16LE').b, File.binread(path)
        end
        assert_raises(NotImplementedError) { task.export(data: 1, flush: true) }
      end
    end
    pipeline.run
  end

  def test_first_reported_failure_is_not_selected_by_definition_order
    pipeline = build_pipeline do |etl|
      etl.task(:extract, 'defined_first', params: { message: 'later' }) { |task| sleep 0.2; raise task.params[:message] }
      etl.task(:extract, 'defined_second', params: { message: 'first reported' }) { |task| raise task.params[:message] }
    end
    error = assert_raises(RuntimeError) { Timeout.timeout(3) { pipeline.run } }
    assert_equal 'first reported', error.message
  end
end
