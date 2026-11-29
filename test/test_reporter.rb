# frozen_string_literal: true
require 'test_helper'
require 'stringio'

class ReporterTest < Minitest::Test
  class Pool
    def with_connection
      yield
    end
  end

  class Model
    class << self
      attr_accessor :events, :writer_threads
      def connection_pool = Pool.new
      def column_names = %w[event execution_id status task_name metadata metrics]
      def create!(attributes)
        writer_threads << Thread.current
        events << attributes
      end
    end
  end

  def setup
    Model.events = Queue.new
    Model.writer_threads = Queue.new
    @logger = Logger.new(StringIO.new)
  end

  def test_owned_async_writer_is_closed_after_run
    config = Rettle.configuration
    old_model, old_reporter = config.report_model, config.reporter
    config.report_model, config.reporter = Model, nil
    result = nil
    pipeline = build_pipeline { |e| result = e.task(:extract, :source) { |t| t.emit(1) } }
    2.times { pipeline.run(logger: @logger); assert_equal [1], result.values }
    threads = []
    threads << Model.writer_threads.pop until Model.writer_threads.empty?
    assert_operator threads.size, :>=, 2
    assert threads.all? { |thread| !thread.alive? }
    events = []
    events << Model.events.pop until Model.events.empty?
    assert_equal 2, events.count { |event| event[:event] == 'pipeline_finish' }
  ensure
    config.report_model, config.reporter = old_model, old_reporter
  end

  def test_caller_owned_reporter_remains_usable
    reporter = Rettle::Reporter::ActiveRecordReporter.new(Model, async: true, logger: @logger)
    pipeline = build_pipeline { |e| e.task(:extract, :source) {} }
    2.times { pipeline.run(logger: @logger, reporter: reporter) }
    events = []
    events << Model.events.pop until Model.events.empty?
    assert_equal 2, events.count { |event| event[:event] == 'pipeline_finish' }
  ensure
    reporter&.close
  end
end
