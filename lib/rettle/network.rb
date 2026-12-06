# frozen_string_literal: true

require_relative "errors"

class Rettle
  class Network
    QUEUE_SIZE = 256
    ProtocolError = Class.new(Rettle::Error)
    ClosedChannelError = Class.new(Rettle::Error)
    CancelledError = Class.new(Rettle::Error)

    # A task input with one channel per worker and transport-independent admission.
    class WorkerPool
      def initialize(type:, queue_size:, workers:)
        @channels = Array.new(workers) { Network.new(type: type, queue_size: queue_size) }
        @limit = queue_size
        @pending = Array.new(workers, 0)
        @active = Array.new(workers, true)
        @next = 0
        @mutex = Mutex.new
        @available = ConditionVariable.new
        @closed = false
        @cancelled = false
      end

      def validate_worker(index)
        return if index.nil?
        raise ArgumentError, "invalid worker index: #{index.inspect}" unless index.is_a?(Integer) && index >= 0 && index < @channels.size
      end

      def push(data, worker: nil)
        raise ArgumentError, "nil is reserved for end of stream" if data.nil?
        validate_worker(worker)
        index = @mutex.synchronize do
          loop do
            raise ClosedChannelError, "channel closed" if @closed || @cancelled || @active.none?
            raise ClosedChannelError, "worker is no longer available" if worker && !@active[worker]
            candidates = worker.nil? ? @channels.size.times.map { |offset| (@next + offset) % @channels.size } : [worker]
            selected = candidates.find { |i| @active[i] && @pending[i] < @limit }
            if selected
              @pending[selected] += 1
              @next = (selected + 1) % @channels.size if worker.nil?
              break selected
            end
            @available.wait(@mutex)
          end
        end
        begin
          @channels[index].push(data)
        rescue Exception
          release(index)
          raise
        end
      end

      def reader(index)
        Reader.new(self, index)
      end

      def read(index)
        value = @channels.fetch(index).pop
        release(index) unless value.nil?
        value
      end

      def retire(index)
        @mutex.synchronize do
          @active[index] = false
          @available.broadcast
          raise ClosedChannelError, "worker exited with pending messages" if @pending[index].positive?
        end
      end

      def release(index)
        @mutex.synchronize do
          @pending[index] -= 1
          @available.broadcast
        end
      end

      def close
        @mutex.synchronize { @closed = true; @available.broadcast }
        @channels.each(&:close)
      end

      def close_reader
        @mutex.synchronize { @cancelled = true; @available.broadcast }
        @channels.each(&:close_reader)
      end

      class Reader
        def initialize(pool, index)
          @pool, @index = pool, index
        end

        def pop
          @pool.read(@index)
        end

        def retire
          @pool.retire(@index)
        end
      end
    end

    def initialize(type: :queue, queue_size: QUEUE_SIZE)
      @type = type
      @queue_size = queue_size
      @cancelled = false
      @read_lock = Mutex.new
      @write_lock = Mutex.new
      setup_channel
    end

    def setup_channel
      case @type
      when :pipe
        @channel = IO.pipe
      when :queue
        @channel = SizedQueue.new(@queue_size)
      else
        raise ArgumentError, "unsupported transport: #{@type.inspect}"
      end
    end

    def read
      return @read_lock.synchronize { read_pipe } if @type == :pipe
      raise CancelledError, "channel cancelled" if @cancelled
      item = @channel.pop
      raise CancelledError, "channel cancelled" if @cancelled
      item
    end

    def pop
      read
    end

    def push(data)
      write(data)
    end

    def read_pipe
      case @type
      when :pipe
        fd = @channel[0]
        raise CancelledError, "channel cancelled" if @cancelled
        return nil if fd.closed?
        header = fd.read(4)
        unless header
          raise CancelledError, "channel cancelled" if @cancelled
          fd.close
          return nil
        end
        raise ProtocolError, "truncated frame header" unless header.bytesize == 4
        size = header.unpack1("N")
        payload = fd.read(size)
        raise ProtocolError, "truncated frame" unless payload && payload.bytesize == size
        begin
          Marshal.load(payload)
        rescue StandardError => e
          raise ProtocolError, "invalid serialized payload: #{e.message}"
        end
      when :queue
        @channel.pop
      end
    rescue ProtocolError
      close_reader
      raise
    rescue IOError
      raise unless @channel[0].closed?
      raise CancelledError, "channel cancelled" if @cancelled
      nil
    end

    def write(data)
      return @write_lock.synchronize { write_item(data) } if @type == :pipe
      write_item(data)
    end

    def write_item(data)
      raise ArgumentError, "nil is reserved for end of stream" if data.nil?
      case @type
      when :pipe
        mdata = Marshal.dump(data)
        raise ArgumentError, "frame too large" if mdata.bytesize > 0xffff_ffff
        fd = @channel[1]
        fd.write [mdata.bytesize].pack("N")
        fd.write mdata
        fd.flush
      when :queue
        @channel.push(data)
      end
    rescue Errno::EPIPE, IOError, ClosedQueueError => e
      raise ClosedChannelError, e.message
    end

    def close_reader
      @cancelled = true
      case @type
      when :pipe
        @channel[0].close unless @channel[0].closed?
      when :queue
        @channel.close
        @channel.clear
      end
    rescue IOError
      # Another thread may have closed the pipe after the closed? check.
    end

    def close
      case @type
      when :pipe
        @channel[1].close unless @channel[1].closed?
      when :queue
        @channel.close
      end
    end
  end
end
