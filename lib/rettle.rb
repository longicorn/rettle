# frozen_string_literal: true

require "logger"
require "securerandom"
require_relative "rettle/reporter"
require_relative "rettle/version"
require_relative "rettle/message"
require_relative "rettle/task"
require_relative "rettle/pipeline"
require_relative "rettle/dsl"

class Rettle
  class << self
    attr_accessor :logger

    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield configuration
    end

    def default_logger
      @default_logger ||= Logger.new($stdout, level: Logger::INFO)
    end
  end

  def initialize
    @builder = DSL::Builder.new
    @pipeline_lock = Mutex.new
    @callbacks = { start: [], finish: [], error: [] }
  end

  def task(*args, **options, &block)
    @pipeline_lock.synchronize { @builder.task(*args, **options, &block) }
  end

  def run(**options)
    pipeline = @pipeline_lock.synchronize do
      @pipeline ||= begin
        compiled = @builder.compile
        @callbacks.each { |event, callbacks| callbacks.each { |callback| compiled.public_send("on_#{event}", &callback) } }
        compiled
      end
    end
    pipeline.run(**options)
  end

  def results
    @pipeline_lock.synchronize { @pipeline ? @pipeline.results : [] }
  end

  %i[start finish error].each do |event|
    define_method("on_#{event}") do |&callback|
      raise ArgumentError, "a callback is required" unless callback
      @pipeline_lock.synchronize do
        @pipeline ? @pipeline.public_send("on_#{event}", &callback) : @callbacks[event] << callback
      end
      self
    end
  end
end
