# frozen_string_literal: true

class Rettle
  class Pipeline

    def initialize(definitions)
      @definitions = definitions
      @run_lock = Mutex.new
      @hooks = { start: [], finish: [], error: [] }
      @hooks_lock = Mutex.new
    end

    def run(**options)
      raise ThreadError, "pipeline is already running" unless @run_lock.try_lock
      begin
        @definitions.each { |definition| definition.result.begin_run }
        execute(**options)
      ensure
        @run_lock.unlock
      end
    end

    %i[start finish error].each do |event|
      define_method("on_#{event}") do |&callback|
        raise ArgumentError, "a callback is required" unless callback
        @hooks_lock.synchronize { @hooks[event] << callback }
        self
      end
    end

    private

    def execute(network: :queue, queue_size: 256, serializer: :marshal, batch_size: 1, batch_serialization: false, logger: nil, reporter: nil, context: {})
      raise ArgumentError, "unsupported transport: #{network.inspect}" unless %i[queue pipe].include?(network)
      raise ArgumentError, 'queue_size must be positive' unless queue_size.is_a?(Integer) && queue_size.positive?
      raise ArgumentError, 'batch_size must be positive' unless batch_size.is_a?(Integer) && batch_size.positive?
      raise ArgumentError, 'batch_serialization must be true or false' unless [true, false].include?(batch_serialization)
      TransportCodec.new(serializer)
      raise ArgumentError, 'serializer :none requires network: :queue' if serializer == :none && network != :queue
      logger ||= Rettle.logger || Rettle.default_logger
      log = lambda do |level, &message|
        logger.public_send(level, &message)
      rescue StandardError
        nil
      end
      config = Rettle.configuration
      reporter ||= config.reporter
      if !reporter && config.report_model
        reporter = Reporter::ActiveRecordReporter.new(config.report_model, async: config.report_async, max_queue_size: config.max_queue_size, logger: logger)
        owned_reporter = true
      end
      reporter ||= Reporter::LoggerReporter.new(logger)
      hooks = @hooks_lock.synchronize { @hooks.transform_values(&:dup) }
      hook_lock = Mutex.new
      notify = lambda do |event, data|
        hooks[event].each do |callback|
          begin
            hook_lock.synchronize { callback.call(data.freeze) }
          rescue StandardError => e
            begin
              logger.error { "[Rettle][Hook] #{e.class}: #{e.message}" }
            rescue StandardError
              nil
            end
          end
        end
      end
      report_lock = Mutex.new
      dispatch = lambda do |method, *args, **kwargs|
        report_lock.synchronize { reporter.public_send(method, *args, **kwargs) }
      rescue StandardError => e
        begin
          logger.error { "[Rettle][Report] #{e.class}: #{e.message}" }
        rescue StandardError
          nil
        end
      end
      execution_id = SecureRandom.uuid
      log.call(:info) { "[Rettle] Pipeline started (#{execution_id})" }
      dispatch.call(:report_pipeline_start, execution_id, context)
      notify.call(:start, { scope: :pipeline, execution_id: execution_id })
      channels = {}
      @definitions.each do |definition|
        log.call(:debug) { "[Rettle] Wiring #{definition.name} to #{definition.targets.join(', ')} using #{network}" }
        channels[definition.name] = Network::WorkerPool.new(type: network, queue_size: queue_size, workers: definition.workers)
      end
      incoming = @definitions.to_h { |d| [d.name, 0] }
      @definitions.each { |d| d.targets.uniq.each { |t| incoming[t] += d.workers } }
      lock = Mutex.new
      events = Queue.new
      gate = Queue.new
      ready = Queue.new
      emitted = @definitions.to_h { |definition| [definition.name, []] }
      emitted_lock = Mutex.new
      threads = []
      pools = @definitions.to_h do |definition|
        [definition.name, { remaining: definition.workers, started: Time.now,
                            clock: Process.clock_gettime(Process::CLOCK_MONOTONIC), workers: {}, failed: false }]
      end
      @definitions.each do |definition|
        dispatch.call(:report_task_start, execution_id, definition.type, definition.name, pools[definition.name][:started])
        notify.call(:start, { scope: :task, execution_id: execution_id, name: definition.name, type: definition.type })
        channels[definition.name].close if incoming[definition.name].zero?
        definition.workers.times do |index|
          log.call(:debug) { "[Rettle] Starting worker ##{index} for #{definition.type}:#{definition.name}" }
          worker = Task.new(type: definition.type, name: definition.name, params: definition.params,
                            watchdog_fd: nil, logger: logger, network: :queue, worker_index: index, pipeline: true)
          input = channels[definition.name].reader(index)
          worker.configure_pipeline(input, definition.targets.to_h { |name| [name, channels[name]] }, transport: network, serializer: serializer, batch_size: batch_size, batch_serialization: batch_serialization, emit: ->(data) { emitted_lock.synchronize { emitted.fetch(definition.name) << data } })
          threads << Thread.new do
            begin
            ready << true
            started = Time.now
            clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            status = :failed
            error = nil
            dispatch.call(:report_task_event, execution_id, definition.name, { event: "worker_start", worker_index: index, started_at: started })
            begin
              gate.pop
              definition.block&.call(worker)
              worker.flush_pipeline
              input.retire
              status = :success
            rescue Exception => e
              status, error = :failed, e
              begin
                worker.logger.error { "Task failed: #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}" }
              rescue StandardError
                # A broken logger must not mask the task failure.
              end
              events << [:error, e]
            ensure
              dispatch.call(:report_task_event, execution_id, definition.name, { event: "worker_finish", worker_index: index, status: status, duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - clock, metrics: worker.metrics.dup })
              lock.synchronize do
                pool = pools[definition.name]
                pool[:workers][index] = worker.metrics.dup
                pool[:failed] ||= status != :success
                pool[:error] ||= error
                pool[:remaining] -= 1
                if pool[:remaining].zero?
                  channels[definition.name].close_reader if incoming[definition.name].positive?
                  totals = {}
                  pool[:workers].each_value do |metrics|
                    metrics.each { |key, value| totals[key] = (totals[key] || 0) + value if value.is_a?(Numeric) }
                  end
                  transit = pool[:workers].values.filter_map { |metrics| value = metrics[:transit]; value if value.is_a?(Hash) && value.key?(:count) && value.key?(:sources) }
                  unless transit.empty?
                    count = transit.sum { |item| item[:count] }
                    total = transit.sum { |item| item[:total] }
                    sources = Hash.new(0)
                    transit.each { |item| item[:sources].each { |source, value| sources[source] += value } }
                    totals[:transit] = { count: count, total: total, min: transit.map { |item| item[:min] }.min,
                                         max: transit.map { |item| item[:max] }.max, average: total / count, sources: sources }
                  end
                  end_to_end = pool[:workers].values.filter_map { |metrics| value = metrics[:end_to_end]; value if value.is_a?(Hash) && value.key?(:count) && value.key?(:total) }
                  unless end_to_end.empty?
                    count = end_to_end.sum { |item| item[:count] }
                    total = end_to_end.sum { |item| item[:total] }
                    totals[:end_to_end] = { count: count, total: total, min: end_to_end.map { |item| item[:min] }.min,
                                            max: end_to_end.map { |item| item[:max] }.max, average: total / count }
                  end
                  totals[:worker_metrics] = pool[:workers]
                  task_status = pool[:failed] ? :failed : :success
                  dispatch.call(:report_task_finish, execution_id, definition.name, task_status, Time.now,
                                Process.clock_gettime(Process::CLOCK_MONOTONIC) - pool[:clock], metrics: totals, error: pool[:error])
                  detail = { scope: :task, execution_id: execution_id, name: definition.name, type: definition.type, status: task_status, error: pool[:error], metrics: totals }
                  notify.call(:error, detail.dup) if pool[:error]
                  notify.call(:finish, detail)
                end
                if status == :success
                  definition.targets.uniq.each do |target|
                    incoming[target] -= 1
                    channels[target].close if incoming[target].zero?
                  end
                end
              end
            end
            rescue Exception => e
              events << [:error, e]
            ensure
              events << [:done, nil]
            end
          end
        end
      end
      threads.size.times { ready.pop }
      threads.size.times { gate.push(true) }
      remaining = threads.size
      first_error = nil
      while remaining.positive?
        event, value = events.pop
        if event == :error
          unless first_error
            first_error = value
            log.call(:warn) { "[Rettle] Stopping remaining workers after failure: #{value.class}: #{value.message}" }
            channels.each_value(&:close_reader)
            threads.each { |thread| thread.kill if thread.alive? }
          end
          break
        else
          remaining -= 1
        end
      end
      threads.each(&:join)
      raise first_error if first_error
      @definitions.each { |definition| definition.result.publish(emitted.fetch(definition.name)) }
      log.call(:info) { "[Rettle] Pipeline completed (#{execution_id})" }
      dispatch.call(:report_pipeline_finish, execution_id, :success)
      notify.call(:finish, { scope: :pipeline, execution_id: execution_id, status: :success })
      nil
    rescue Exception => e
      if execution_id
        log&.call(:error) { "[Rettle] Pipeline failed (#{execution_id}): #{e.class}: #{e.message}" }
        dispatch&.call(:report_pipeline_finish, execution_id, :failed, error: e)
        notify&.call(:error, { scope: :pipeline, execution_id: execution_id, status: :failed, error: e })
        notify&.call(:finish, { scope: :pipeline, execution_id: execution_id, status: :failed, error: e })
      end
      raise
    ensure
      threads&.each { |thread| thread.kill if thread.alive? }
      threads&.each(&:join)
      channels&.each_value { |channel| channel.close; channel.close_reader }
      dispatch&.call(:flush, timeout: 5)
      dispatch&.call(:close, timeout: 5) if owned_reporter
    end
  end
end
