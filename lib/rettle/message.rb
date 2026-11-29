# frozen_string_literal: true

require "delegate"

class Rettle
  # A payload and its provenance as it travels through a pipeline.
  class Message < SimpleDelegator
    attr_reader :from, :origin, :hops, :timestamp, :metadata, :sent_at

    def initialize(payload, from:, origin: nil, hops: nil, timestamp: nil, metadata: nil)
      super(payload)
      @from = from.to_s
      @origin = (origin || from).to_s
      @hops = hops ? hops.map(&:to_s) : [@origin]
      @timestamp = timestamp || Time.now
      @sent_at = Time.now
      @metadata = metadata ? metadata.dup : {}
    end

    def raw
      __getobj__
    end
  end
end
