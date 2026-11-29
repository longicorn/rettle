require 'test_helper'
require 'stringio'
require 'logger'

class LoggerTest < Minitest::Test
  def test_configuration_context_and_lazy_blocks
    global_io = StringIO.new
    local_io = StringIO.new
    Rettle.logger = Logger.new(global_io)
    local = Logger.new(local_io, level: Logger::INFO)
    pipeline = build_pipeline do |etl|
      etl.task(:extract, 'source') do |task|
      task.logger.debug { task.emit('debug evaluated'); 'hidden' }
      task.logger('hello')
      task.logger.warn('warning')
      end
    end
    pipeline.run(logger: local)
    assert_empty pipeline.results
    assert_includes local_io.string, '[Rettle][extract:source#0] hello'
    assert_includes local_io.string, '[Rettle][extract:source#0] warning'
    assert_empty global_io.string
  ensure
    Rettle.logger = nil
  end

  def test_declarative_runtime_logs_lifecycle_and_worker_wiring
    output = StringIO.new
    logger = Logger.new(output, level: Logger::DEBUG)
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) { |task| task.send(1) }
      e.task(:load, :sink) { |task| task.each_recv {} }
    end
    pipeline.run(logger: logger, reporter: Rettle::Reporter::Base.new)
    assert_includes output.string, '[Rettle] Pipeline started'
    assert_includes output.string, '[Rettle] Wiring source to sink using queue'
    assert_includes output.string, '[Rettle] Starting worker #0 for extract:source'
    assert_includes output.string, '[Rettle] Pipeline completed'
  end

  def test_task_failure_is_logged_and_propagated
    output = StringIO.new
    pipeline = build_pipeline { |etl| etl.task(:extract, 'broken') { raise 'oops' } }
    assert_raises(RuntimeError) { pipeline.run(logger: Logger.new(output)) }
    assert_includes output.string, '[Rettle][extract:broken#0] Task failed: RuntimeError: oops'
    assert_includes output.string, __FILE__
  end
end
