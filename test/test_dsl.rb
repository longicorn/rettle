# frozen_string_literal: true
require_relative 'test_helper'
require 'timeout'
require 'stringio'

class TestDSL < Minitest::Test
  def test_fan_in_workers_and_lineage
    pipeline = build_pipeline do |etl|
      etl.task(:extract, :a, to: :middle) { |t| 20.times { |i| t.send(i) } }
      etl.task(:extract, :b, to: :middle) { |t| 20.times { |i| t.send(i) } }
      etl.task(:transform, :middle, workers: 3, to: :sink) { |t| t.each_recv { |m| t.send(m) } }
      @sink = etl.task(:load, :sink) { |t| t.each_recv { |m| t.emit([m.raw, m.from, m.origin, m.hops]) } }
    end
    %i[queue pipe].each do |network|
      Timeout.timeout(5) { pipeline.run(network: network, queue_size: 2) }
      results = @sink.values
      assert_equal 40, results.size
      assert_equal %w[a b], results.map { |row| row[2] }.uniq.sort
      assert results.all? { |row| row[1] == 'middle' && row[3] == [row[2], 'middle'] }
    end
  end

  def test_failure_stops_other_workers
    pipeline = build_pipeline do |e|
      e.task(:extract, :a) { raise "boom" }
      e.task(:load, :b) { |t| t.each_recv {} }
    end
    error = assert_raises(RuntimeError) { Timeout.timeout(5) { pipeline.run } }
    assert_equal "boom", error.message
  end

  def test_export_batches_and_definition_snapshot
    params = { values: [1, 2, 3] }
    targets = [:sink]
    builder = nil
    pipeline = build_pipeline do |e|
      builder = e
      e.task(:extract, :source, to: targets, params: params) { |t| t.params[:values].each { |v| t.send(v) } }
      @sink = e.task(:load, :sink) { |t| t.export(size: 2) { |batch| t.emit(batch) } }
    end
    params[:values] << 4
    targets << :missing
    Timeout.timeout(5) { pipeline.run }
    assert_equal [[1, 2], [3]], @sink.values
    assert_raises(FrozenError) { builder.task(:load, :later) {} }
  end

  def test_fan_out_routes_and_broadcasts
    pipeline = build_pipeline do |e|
      e.task(:extract, :source, to: [:a, :b]) { |t| t.send(1); t.send(2, to: :b) }
      @a = e.task(:load, :a, to: []) { |t| t.each_recv { |m| t.emit([:a, m.raw]) } }
      @b = e.task(:load, :b, to: []) { |t| t.each_recv { |m| t.emit([:b, m.raw]) } }
    end
    Timeout.timeout(5) { pipeline.run }
    assert_equal [[:a, 1], [:b, 1], [:b, 2]], (@a.values + @b.values).sort
  end

  def test_worker_metrics_are_aggregated
    reporter = Class.new(Rettle::Reporter::Base) do
      attr_reader :finishes
      def initialize; @finishes = []; end
      def report_task_finish(id, name, status, time, duration, metrics:, error: nil)
        @finishes << [name, status, metrics]
      end
    end.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source, workers: 3) { |t| t.report(count: 2) }
    end
    pipeline.run(reporter: reporter)
    assert_equal 1, reporter.finishes.size
    assert_equal 6, reporter.finishes.first[2][:count]
    assert_equal 3, reporter.finishes.first[2][:worker_metrics].size
  end

  def test_transit_metrics_include_sources
    reporter = Class.new(Rettle::Reporter::Base) do
      attr_reader :finishes
      def initialize; @finishes = {}; end
      def report_task_finish(id, name, status, time, duration, metrics:, error: nil)
        @finishes[name] = metrics
      end
    end.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) { |t| 5.times { |i| t.send(i) } }
      e.task(:load, :sink, workers: 2) { |t| t.each_recv {} }
    end
    pipeline.run(reporter: reporter)
    transit = reporter.finishes['sink'][:transit]
    assert_equal 5, transit[:count]
    assert_equal 5, transit[:sources]['source']
    assert_operator transit[:average], :>=, 0
    assert_equal 5, reporter.finishes['sink'][:end_to_end][:count]
    assert_operator reporter.finishes['sink'][:end_to_end][:average], :>=, transit[:average]
  end

  def test_failure_cancels_a_blocked_producer_on_both_transports
    %i[queue pipe].each do |network|
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| loop { t.send('x' * 1024) } }
        e.task(:load, :sink) { |_t| raise 'sink failed' }
      end
      error = assert_raises(RuntimeError) { Timeout.timeout(5) { pipeline.run(network: network, queue_size: 1) } }
      assert_equal 'sink failed', error.message
    end
  end

  def test_upstream_failure_does_not_run_post_stream_cleanup
    %i[queue pipe].each do |network|
      received = Queue.new
      cleanup = Queue.new
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| t.send(1); received.pop; raise 'upstream failed' }
        e.task(:load, :sink) { |t| t.each_recv { received << true }; cleanup << true }
      end
      error = assert_raises(RuntimeError) do
        Timeout.timeout(5) { pipeline.run(network: network, reporter: Rettle::Reporter::Base.new) }
      end
      assert_equal 'upstream failed', error.message
      assert cleanup.empty?, "post-stream cleanup ran for #{network}"
    end
  end

  def test_simultaneous_failures_do_not_deadlock
    20.times do
      pipeline = build_pipeline do |e|
        e.task(:extract, :source, workers: 4) { raise 'worker failure' }
      end
      error = assert_raises(RuntimeError) { Timeout.timeout(2) { pipeline.run(reporter: Rettle::Reporter::Base.new) } }
      assert_equal 'worker failure', error.message
    end
  end

  def test_concurrent_runs_are_rejected_without_corrupting_results
    started = Queue.new
    release = Queue.new
    pipeline = build_pipeline do |e|
      @source = e.task(:extract, :source) { |t| started << true; release.pop; t.emit(42) }
    end
    thread = Thread.new { pipeline.run(reporter: Rettle::Reporter::Base.new) }
    started.pop
    assert_raises(ThreadError) { pipeline.run(reporter: Rettle::Reporter::Base.new) }
    release << true
    thread.value
    assert_equal [42], @source.values
  ensure
    release << true if thread&.alive?
    thread&.join
  end

  def test_broadcast_branches_receive_independent_payloads
    changed = Queue.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source, to: [:a, :b]) { |t| t.send({ items: [] }) }
      e.task(:load, :a, to: []) { |t| t.each_recv { |m| m[:items] << 1; changed << true } }
      @b = e.task(:load, :b, to: []) { |t| t.each_recv { |m| changed.pop; t.emit(m[:items]) } }
    end
    %i[queue pipe].each do |network|
      Timeout.timeout(5) { pipeline.run(network: network, reporter: Rettle::Reporter::Base.new) }
      assert_equal [[]], @b.values
    end
  end

  def test_early_consumer_exit_unblocks_producer
    %i[queue pipe].each do |transport|
      pipeline = build_pipeline do |e|
        e.task(:extract, :source) { |t| 10_000.times { t.send('x' * 1024) } }
        e.task(:load, :sink) { |_t| }
      end
      assert_raises(Rettle::Network::ClosedChannelError) do
        Timeout.timeout(5) { pipeline.run(network: transport, queue_size: 1, reporter: Rettle::Reporter::Base.new) }
      end
    end
  end

  def test_sent_values_are_snapshots
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) do |t|
        value = { items: [] }
        t.send(value)
        value[:items] << 1
        value[:items] << 2
      end
      @sink = e.task(:load, :sink) { |t| t.each_recv { |m| t.emit(m.raw) } }
    end
    %i[queue pipe].each do |transport|
      Timeout.timeout(5) { pipeline.run(network: transport, reporter: Rettle::Reporter::Base.new) }
      assert_includes @sink.values, { items: [] }
    end
  end

  def test_failure_logs_worker_context
    output = StringIO.new
    logger = Logger.new(output)
    pipeline = build_pipeline { |e| e.task(:extract, :source) { raise 'broken' } }
    assert_raises(RuntimeError) { pipeline.run(logger: logger, reporter: Rettle::Reporter::Base.new) }
    assert_includes output.string, '[Rettle][extract:source#0]'
    assert_includes output.string, 'RuntimeError: broken'
  end

  def test_task_params_are_immutable_per_worker
    pipeline = build_pipeline do |e|
      @source = e.task(:extract, :source, params: { values: ['one'] }) do |t|
        t.emit([t.params.frozen?, t.params[:values].frozen?, t.params[:values].first.frozen?])
      end
    end
    pipeline.run(reporter: Rettle::Reporter::Base.new)
    assert_equal [[true, true, true]], @source.values
  end

  def test_broken_reporter_and_logger_do_not_hide_task_failure
    reporter = Class.new(Rettle::Reporter::Base) do
      def report_task_event(*) = raise('report failed')
    end.new
    logger = Class.new do
      def error(*) = raise('log failed')
    end.new
    pipeline = build_pipeline { |e| e.task(:extract, :source) { raise 'original' } }
    error = assert_raises(RuntimeError) { Timeout.timeout(5) { pipeline.run(logger: logger, reporter: reporter) } }
    assert_equal 'original', error.message
  end

  def test_duplicate_disconnected_and_invalid_workers_are_rejected
    assert_raises(Rettle::DSL::DuplicateTaskError) do
      build_pipeline { |e| e.task(:extract, :same) {}; e.task(:load, 'same') {} }
    end
    assert_raises(Rettle::DSL::DisconnectedGraphError) do
      build_pipeline { |e| e.task(:extract, :a, to: []) {}; e.task(:load, :b, to: []) {} }.run
    end
    [0, -1, :invalid].each do |workers|
      assert_raises(ArgumentError) { build_pipeline { |e| e.task(:extract, :a, workers: workers) {} } }
    end
  end

  def test_auto_connection_ignores_task_type
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) { |t| t.send(10) }
      @sink = e.task(:load, :sink) { |t| t.each_recv { |m| t.emit(m.raw) } }
    end
    pipeline.run(reporter: Rettle::Reporter::Base.new)
    assert_equal [10], @sink.values
  end

  def test_reporter_callbacks_are_serialized_across_workers
    reporter = Class.new(Rettle::Reporter::Base) do
      attr_reader :overlap
      def initialize; @active = false; @overlap = false; end
      def report_task_event(*)
        @overlap ||= @active
        @active = true
        sleep 0.001
        @active = false
      end
    end.new
    pipeline = build_pipeline { |e| e.task(:extract, :source, workers: 8) {} }
    pipeline.run(reporter: reporter)
    refute reporter.overlap
  end

  def test_failed_run_reports_every_worker_before_pipeline_finish
    reporter = Class.new(Rettle::Reporter::Base) do
      attr_reader :events
      def initialize; @events = []; end
      def report_task_event(_id, name, data); @events << [name, data[:event], data[:status]]; end
      def report_pipeline_finish(_id, status, error: nil); @events << [:pipeline, status]; end
    end.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source, workers: 4) { raise 'failed' }
    end
    assert_raises(RuntimeError) { pipeline.run(reporter: reporter, logger: Logger.new(File::NULL)) }
    assert_equal 4, reporter.events.count { |event| event[1] == 'worker_finish' }
    assert_equal [:pipeline, :failed], reporter.events.last
  end

  def test_task_block_can_capture_external_state
    shared = []
    pipeline = build_pipeline do |e|
      @source = e.task(:extract, :source) { |t| shared << :called; t.emit(shared) }
    end
    pipeline.run(reporter: Rettle::Reporter::Base.new)
    assert_equal [[:called]], @source.values
    assert_equal [:called], shared
  end

  def test_lifecycle_hooks_report_pipeline_and_task_events
    events = []
    pipeline = build_pipeline { |e| e.task(:extract, :source) { |t| t.report(count: 2) } }
    pipeline.on_start { |event| events << [:start, event] }
            .on_finish { |event| events << [:finish, event] }
            .on_error { |event| events << [:error, event] }
    pipeline.run(reporter: Rettle::Reporter::Base.new)
    assert_equal [[:start, :pipeline], [:start, :task], [:finish, :task], [:finish, :pipeline]], events.map { |kind, event| [kind, event[:scope]] }
    assert_equal 2, events.find { |kind, event| kind == :finish && event[:scope] == :task }[1][:metrics][:count]
  end

  def test_lifecycle_hook_errors_do_not_hide_task_failure
    events = []
    pipeline = build_pipeline { |e| e.task(:extract, :source) { raise 'original' } }
    pipeline.on_start { raise 'hook failed' }
            .on_error { |event| events << [event[:scope], event[:error].message] }
    error = assert_raises(RuntimeError) { pipeline.run(logger: Logger.new(File::NULL), reporter: Rettle::Reporter::Base.new) }
    assert_equal 'original', error.message
    assert_includes events, [:task, 'original']
    assert_includes events, [:pipeline, 'original']
  end

  def test_worker_finalization_errors_reach_the_caller
    bad_metric = Class.new(Numeric) do
      def coerce(_other); raise TypeError, 'invalid metric'; end
    end.new
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) { |t| t.report(value: bad_metric) }
    end
    assert_raises(TypeError) do
      Timeout.timeout(3) { pipeline.run(reporter: Rettle::Reporter::Base.new, logger: Logger.new(File::NULL)) }
    end
  end

  def test_custom_transit_metric_does_not_corrupt_receive_statistics
    pipeline = build_pipeline do |e|
      e.task(:extract, :source) { |t| t.send(1) }
      @sink = e.task(:load, :sink) { |t| t.report(transit: 7); t.each_recv { |m| t.emit(m.raw) } }
    end
    Timeout.timeout(3) { pipeline.run(reporter: Rettle::Reporter::Base.new) }
    assert_equal [1], @sink.values
  end

  def test_validation_precedes_execution
    assert_raises(Rettle::DSL::UndefinedTaskError) { build_pipeline { |e| e.task(:extract, :a, to: :missing) {} }.run }
    assert_raises(Rettle::DSL::CyclicDependencyError) { build_pipeline { |e| e.task(:extract, :a, to: :b) {}; e.task(:load, :b, to: :a) {} }.run }
  end
end

class TestInstanceDSL < Minitest::Test
  def test_instance_definition_runs_and_can_be_reused
    etl = Rettle.new
    etl.task(:extract, 'source') { |task| task.send(42) }
    sink = etl.task(:load, 'sink') { |task| task.each_recv { |message| task.emit(message.raw) } }
    events = []
    etl.on_finish { |event| events << event[:scope] }
    2.times { etl.run; assert_equal [42], sink.values }
    assert_includes events, :pipeline
    assert_raises(FrozenError) { etl.task(:load, 'late') {} }
  end

  def test_invalid_graph_is_rejected_before_execution
    ran = false
    etl = Rettle.new
    etl.task(:extract, 'source', to: 'missing') { ran = true }
    assert_raises(Rettle::DSL::UndefinedTaskError) { etl.run }
    refute ran
  end
end

class TestTaskEmissions < Minitest::Test
  def test_no_emissions_yield_empty_results_and_ignore_block_return
    etl = Rettle.new
    result = etl.task(:extract, :source, workers: 2) { :ignored }
    etl.run(reporter: Rettle::Reporter::Base.new, logger: Logger.new(File::NULL))
    assert_equal [], result.values
  end

  def test_emissions_are_separate_per_task_and_shared_across_workers
    etl = Rettle.new
    source = etl.task(:extract, :source) { |task| 100.times { |n| task.send(n) }; task.emit(:source) }
    transform = etl.task(:transform, :double, workers: 4) do |task|
      task.each_recv { |message| task.emit(message.raw * 2) }
      :ignored_return
    end
    assert_raises(RuntimeError) { source.values }
    2.times do
      etl.run(reporter: Rettle::Reporter::Base.new, logger: Logger.new(File::NULL))
      assert_equal [:source], source.values
      assert_equal (0...100).map { |n| n * 2 }, transform.values.sort
    end
  end

  def test_emitted_values_are_snapshots_and_failure_invalidates_results
    fail_next = false
    etl = Rettle.new
    result = etl.task(:extract, :source) do |task|
      raise 'failure' if fail_next
      value = [1]
      task.emit(value)
      value << 2
      task.emit(nil)
      :ignored_return
    end
    etl.run(reporter: Rettle::Reporter::Base.new, logger: Logger.new(File::NULL))
    assert_equal [[1], nil], result.values
    fail_next = true
    assert_raises(RuntimeError) { etl.run(reporter: Rettle::Reporter::Base.new, logger: Logger.new(File::NULL)) }
    assert_raises(RuntimeError) { result.values }
  end
end
