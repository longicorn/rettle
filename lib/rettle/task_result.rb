# frozen_string_literal: true

class Rettle
  # Holds values emitted by one logical task during the latest successful run.
  class TaskResult
    def initialize
      @lock = Mutex.new
      @values = nil
    end

    def values
      @lock.synchronize do
        raise RuntimeError, "task result is unavailable until the pipeline succeeds" unless @values
        @values.dup
      end
    end

    def begin_run
      @lock.synchronize { @values = nil }
    end

    def publish(values)
      @lock.synchronize { @values = values.freeze }
    end
  end
end
