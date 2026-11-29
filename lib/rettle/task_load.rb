# frozen_string_literal: true

class Rettle
  module TaskLoad
    def exporter(data)
      raise NotImplementedError, "define an exporter for this task"
    end

    def export(data: nil, size: 1000, flush: false, &block)
      raise ArgumentError, "size must be positive" unless size.is_a?(Integer) && size.positive?
      if block && @pipeline_input && data.nil? && !flush
        batch = []
        each_recv do |message|
          batch << (message.is_a?(Rettle::Message) ? message.raw : message)
          if batch.size >= size
            block.call(batch)
            batch = []
          end
        end
        block.call(batch) unless batch.empty?
        return
      end
      @_export_cache ||= []
      @_export_cache << data unless data.nil?

      if flush || @_export_cache.size >= size
        (block ? block.call(@_export_cache) : exporter(@_export_cache)) if @_export_cache.size.nonzero?
        @_export_cache = []
      end
    end
  end
end
