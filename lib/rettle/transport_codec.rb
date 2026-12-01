# frozen_string_literal: true

require "json"

class Rettle
  # Encodes pipeline messages, including provenance, independently of the channel.
  class TransportCodec
    def initialize(name)
      raise ArgumentError, "unsupported serializer: #{name.inspect}" unless %i[marshal json none].include?(name)
      @name = name
    end

    def dump(messages)
      # The caller reuses its batch buffer after publishing. Preserve shared
      # message references while giving the receiver its own container.
      return messages.dup if @name == :none
      return Marshal.dump(messages) if @name == :marshal
      JSON.generate(messages.map do |m|
        [m.raw, m.from, m.origin, m.hops, m.timestamp.to_r.to_s, m.metadata, m.sent_at.to_r.to_s]
      end)
    end

    def load(bytes)
      return bytes if @name == :none
      return Marshal.load(bytes) if @name == :marshal
      JSON.parse(bytes).map do |raw, from, origin, hops, timestamp, metadata, sent_at|
        message = Message.new(raw, from: from, origin: origin, hops: hops,
                              timestamp: Time.at(Rational(timestamp)), metadata: metadata)
        message.instance_variable_set(:@sent_at, Time.at(Rational(sent_at)))
        message
      end
    end
  end
end
