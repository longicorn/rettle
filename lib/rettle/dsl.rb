# frozen_string_literal: true

require "etc"

class Rettle
  module DSL
    DuplicateTaskError = Class.new(ArgumentError)
    UndefinedTaskError = Class.new(ArgumentError)
    CyclicDependencyError = Class.new(ArgumentError)
    DisconnectedGraphError = Class.new(ArgumentError)
    Definition = Struct.new(:type, :name, :targets, :workers, :params, :block, :result, keyword_init: true)

    class Builder
      def initialize
        @definitions = []
      end

      def task(type, name, to: nil, workers: 1, params: {}, &block)
        raise FrozenError, "pipeline definition is compiled" if @compiled
        name = name.to_s
        raise DuplicateTaskError, name if @definitions.any? { |d| d.name == name }
        raise ArgumentError, "invalid task type: #{type}" unless %i[extract transform load].include?(type)
        workers = Etc.nprocessors if workers == :cpu
        raise ArgumentError, "workers must be positive" unless workers.is_a?(Integer) && workers.positive?
        result = TaskResult.new
        @definitions << Definition.new(result: result, type: type, name: name.dup.freeze, targets: to.nil? ? nil : Array(to).map { |target| target.to_s.dup.freeze }.uniq, workers: workers, params: Marshal.load(Marshal.dump(params)), block: block)
        result
      end

      def compile
        @definitions.each_with_index do |definition, index|
          definition.targets ||= @definitions[index + 1] ? [@definitions[index + 1].name] : []
          definition.targets.each do |target|
            raise UndefinedTaskError, target unless @definitions.any? { |d| d.name == target }
          end
        end
        state = {}
        visit = lambda do |name, path|
          raise CyclicDependencyError, (path + [name]).join(' -> ') if state[name] == :visiting
          return if state[name] == :done
          state[name] = :visiting
          @definitions.find { |d| d.name == name }.targets.each { |target| visit.call(target, path + [name]) }
          state[name] = :done
        end
        @definitions.each { |d| visit.call(d.name, []) }
        if @definitions.size > 1
          visited = []
          walk = lambda do |name|
            return if visited.include?(name)
            visited << name
            d = @definitions.find { |item| item.name == name }
            (d.targets + @definitions.select { |item| item.targets.include?(name) }.map(&:name)).each { |n| walk.call(n) }
          end
          walk.call(@definitions.first.name)
          raise DisconnectedGraphError, 'disconnected tasks' unless visited.size == @definitions.size
        end
        snapshot = @definitions.map do |definition|
          Definition.new(**definition.to_h.merge(targets: definition.targets.dup.freeze, params: Marshal.load(Marshal.dump(definition.params)))).freeze
        end.freeze
        @compiled = true
        Pipeline.new(snapshot)
      end
    end
  end

end
