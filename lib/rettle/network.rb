# frozen_string_literal: true

require_relative "errors"

class Rettle
  class Network
    QUEUE_SIZE = 256
    ProtocolError = Class.new(Rettle::Error)
    ClosedChannelError = Class.new(Rettle::Error)
    CancelledError = Class.new(Rettle::Error)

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
        header = fd.gets
        unless header
          raise CancelledError, "channel cancelled" if @cancelled
          fd.close
          return nil
        end
        raise ProtocolError, "invalid frame header" unless header.match?(/\A[0-9]+\n\z/)
        size = header.to_i
        payload = fd.read(size)
        raise ProtocolError, "truncated frame" unless payload && payload.bytesize == size
        raise ProtocolError, "invalid frame payload" unless payload.match?(/\A(?:[0-9a-f]{2})+\z/)
        begin
          Marshal.load([payload].pack("h*"))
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
        mdata = Marshal.dump(data).unpack("h*")[0]
        fd = @channel[1]
        fd.write mdata.size
        fd.write "\n"
        fd.flush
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
