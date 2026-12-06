# frozen_string_literal: true

require_relative "network"
require_relative "transport_codec"
require_relative "task_common"
require_relative "task_extract"
require_relative "task_transform"
require_relative "task_load"
require 'forwardable'
require_relative "logger"

class Rettle
  class Task
    extend Forwardable

    def initialize(type:, name:, params: {}, network: :queue, watchdog_fd:, on_failure: nil, logger: nil, report_dispatch: nil, execution_id: nil, worker_index: nil, pipeline: false)
      logger ||= Rettle.respond_to?(:default_logger) ? Rettle.default_logger : Logger.new($stdout, level: Logger::INFO)
      @logger_proxy = TaskLoggerProxy.new(logger, type: type, name: name, worker_index: worker_index)
      @worker_index = worker_index
      @report_dispatch, @execution_id = report_dispatch, execution_id
      @metrics = {}
      @runtime_metrics = {}
      @params = Marshal.load(Marshal.dump(params))
      freeze_params(@params) if pipeline
      @type = type
      @name = name
      @watchdog_fd = watchdog_fd
      @on_failure = on_failure
      # extract task is not recv
      @network = Network.new(type: network) if !pipeline && type != :extract

      type_name = type.to_s[0].upcase + type.to_s[1..]
      class_name = Object.const_get("::Rettle::Task#{type_name}")
      extend class_name
      class_name = Object.const_get("::Rettle::TaskCommon")
      extend class_name
    end
    attr_reader :name, :network, :error, :params, :worker_index
    attr_accessor :proc
    def metrics
      @metrics.merge(@runtime_metrics)
    end

    def freeze_params(value, seen = {})
      return value if seen[value.object_id]
      seen[value.object_id] = true
      case value
      when Hash
        value.each { |key, item| freeze_params(key, seen); freeze_params(item, seen) }
      when Array
        value.each { |item| freeze_params(item, seen) }
      else
        value.instance_variables.each { |name| freeze_params(value.instance_variable_get(name), seen) }
      end
      value.freeze
    end
    private :freeze_params

    def logger(message = nil, positional_level = nil, level: :info, &block)
      return @logger_proxy if message.nil? && !block && positional_level.nil?

      @logger_proxy.public_send(positional_level || level, message, &block)
    end

    def each_recv
      if block_given?
        while true do
          data = @pipeline_input ? pipeline_receive : read
          break if data.nil?
          record_transit(data) if @pipeline_input && data.is_a?(Rettle::Message)
          yield data
        end
      end
    end

    def record_transit(message)
      elapsed = Time.now - message.sent_at
      stats = (@runtime_metrics[:transit] ||= { count: 0, total: 0.0, min: nil, max: nil, sources: {} })
      stats[:count] += 1
      stats[:total] += elapsed
      stats[:min] = [stats[:min], elapsed].compact.min
      stats[:max] = [stats[:max], elapsed].compact.max
      stats[:sources][message.from] = stats[:sources].fetch(message.from, 0) + 1
      end_to_end = Time.now - message.timestamp
      overall = (@runtime_metrics[:end_to_end] ||= { count: 0, total: 0.0, min: nil, max: nil })
      overall[:count] += 1
      overall[:total] += end_to_end
      overall[:min] = [overall[:min], end_to_end].compact.min
      overall[:max] = [overall[:max], end_to_end].compact.max
    end

    def configure_pipeline(input, outputs, transport:, emit:, serializer: :marshal, batch_size: 1, batch_serialization: false)
      @pipeline_input, @pipeline_outputs = input, outputs
      @pipeline_transport = transport
      @pipeline_emit = emit
      @pipeline_codec = TransportCodec.new(serializer)
      @legacy_transport = serializer == :marshal && batch_size == 1 && !batch_serialization
      @batch_serialization = batch_serialization
      @batch_size = batch_size
      @outbound_batches = Hash.new { |hash, key| hash[key] = [] }
      @inbound_batch = []
    end

    def pipeline_receive
      return @pipeline_input.pop if @legacy_transport
      while @inbound_batch.empty?
        batch = @pipeline_input.pop
        return nil if batch.nil?
        @inbound_batch = @batch_serialization ? @pipeline_codec.load(batch) : batch
      end
      item = @inbound_batch.shift
      @batch_serialization ? item : @pipeline_codec.load(item).first
    end

    def flush_pipeline
      @outbound_batches.each do |(target, worker), batch|
        next if batch.empty?
        flush_pipeline_target(target, worker, batch)
      end
    end

    def flush_pipeline_target(target, worker, batch)
      payload = @batch_serialization ? @pipeline_codec.dump(batch) : batch.dup
      @pipeline_outputs.fetch(target).push(payload, worker: worker)
      batch.clear
    end

    def send(data, to: nil, origin: nil, metadata: nil, worker: nil)
      if @pipeline_outputs
        targets = to ? [to.to_s] : @pipeline_outputs.keys
        targets.each { |target| raise ArgumentError, "unknown target: #{target}" unless @pipeline_outputs.key?(target) }
        if worker == :same
          raise ArgumentError, "worker index is unavailable" if @worker_index.nil?
          worker = @worker_index
        end
        unless worker.nil? || (worker.is_a?(Integer) && worker >= 0)
          raise ArgumentError, "invalid worker index: #{worker.inspect}"
        end
        targets.each { |target| @pipeline_outputs.fetch(target).validate_worker(worker) }
        message = if data.is_a?(Rettle::Message)
          Rettle::Message.new(data.raw, from: @name, origin: origin || data.origin,
                              hops: data.hops + [@name.to_s], timestamp: data.timestamp,
                              metadata: metadata || data.metadata)
        else
          Rettle::Message.new(data, from: @name, origin: origin, metadata: metadata)
        end
        if @legacy_transport && @pipeline_transport == :pipe && targets.size == 1
          @pipeline_outputs.fetch(targets.first).push(message, worker: worker)
        elsif @legacy_transport && !targets.empty?
          snapshot = Marshal.dump(message)
          targets.each { |target| @pipeline_outputs.fetch(target).push(Marshal.load(snapshot), worker: worker) }
        elsif !targets.empty?
          snapshot = @batch_serialization ? message : @pipeline_codec.dump([message])
          targets.each do |target|
            batch = @outbound_batches[[target, worker]]
            batch << snapshot
            if batch.size >= @batch_size
              flush_pipeline_target(target, worker, batch)
            end
          end
        end
        return
      end
      raise ArgumentError, "extract tasks have no input channel" unless @network
      write(data)
    end

    def emit(data)
      raise "task result collection is unavailable" unless @pipeline_emit
      @pipeline_emit.call(Marshal.load(Marshal.dump(data)))
      nil
    end

    def report(metrics = {}, **metadata)
      @metrics.merge!(metrics).merge!(metadata)
    end

    def run
      @thread = Thread.new do
        started = Time.now
        clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @report_dispatch&.call(:report_task_start, @execution_id.call, @type, @name, started)
        status = :failed
        @proc.call
        status = :success
      rescue Exception => e # Notify the supervisor even for non-StandardError task failures.
        status = :failed
        @error = e
        logger.error { "Task failed: #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}" }
        @on_failure&.call(e)
        @watchdog_fd.write("1")
        @watchdog_fd.flush
      ensure
        if clock
          status ||= :failed
          duration = Process.clock_gettime(Process::CLOCK_MONOTONIC) - clock
          @report_dispatch&.call(:report_task_finish, @execution_id.call, @name, status, Time.now, duration, metrics: @metrics.dup, error: @error)
        end
        @network&.close_reader
      end if @proc
    end

    delegate read: :@network
    delegate write: :@network
    delegate close: :@network
    def join
      @thread&.join
    end

    def kill
      @thread&.kill
    end
  end
end
