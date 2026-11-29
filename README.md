# Rettle

[日本語 (Japanese)](README.ja.md)

Rettle is a small experimental personal ETL framework

## Installation

in Gemfile

```
gem 'rettle', git: 'git@github.com:longicorn/rettle.git', branch: 'master'
```

```shell
$ bundle install
```

## Usage

### Linear pipeline

```mermaid
flowchart LR
    source["source: extract"] -->|"1, 2, 3"| double["double: transform, 2 workers"]
    double -->|"2, 4, 6"| collect["collect: load"]
    collect -->|emit| results["etl.results"]
```

`Rettle.new` collects tasks, and `run` builds and validates the graph before execution. When `to:` is omitted, a task connects to the next task in definition order.

```ruby
etl = Rettle.new
etl.task(:extract, 'source', params: { values: [1, 2, 3] }) do |task|
  task.params[:values].each { |value| task.send(value) }
end

etl.task(:transform, 'double', workers: 2) do |task|
  task.each_recv { |message| task.send(message.raw * 2) }
end

etl.task(:load, 'collect') do |task|
  task.each_recv { |message| task.emit(message.raw) }
end
etl.run
p etl.results.sort # => [2, 4, 6]
```

In the diagram, arrows show task-to-task messages. `source` sends each value from `params`; the two `double` workers compete for those messages, so each value is processed once. Each worker doubles its value and sends it to `collect`, which emits it into `etl.results`. Worker scheduling can change the arrival order, so the example sorts the results.

`task.each_recv` yields a `Rettle::Message`: payload methods delegate to the underlying object, while `message.from`, `message.origin`, `message.hops` and `message.raw` expose provenance and the original payload.

### Routing

```mermaid
flowchart LR
    source["source: extract"] -->|"2, 4"| even["even: load"]
    source -->|"1, 3"| odd["odd: load"]
    even -->|emit| results["etl.results"]
    odd -->|emit| results
```

Use `to:` to declare downstream targets. `task.send(data, to: 'name')` selects a target; omitting `to:` broadcasts to all targets. Multiple sources can target the same task for fan-in. Use `to: []` for a terminal task that is not last in definition order.

```ruby
etl = Rettle.new
etl.task(:extract, 'source', to: ['even', 'odd']) do |task|
  (1..4).each { |value| task.send(value, to: value.even? ? 'even' : 'odd') }
end
etl.task(:load, 'even', to: []) { |task| task.each_recv { |m| task.emit(['even', m.raw]) } }
etl.task(:load, 'odd', to: []) { |task| task.each_recv { |m| task.emit(['odd', m.raw]) } }
etl.run
p etl.results.sort # => [["even", 2], ["even", 4], ["odd", 1], ["odd", 3]]
```

Here `source` selects `even` or `odd` for each value. Each load task emits a pair containing its name and the received value; the diagram shows these paths and the shared results collection. `to: []` keeps `even` terminal instead of connecting it to the next definition, `odd`.

Task parameters are copied and frozen. Sent messages and emitted results are copied using `Marshal`, so their payloads must be serializable. Ruby blocks can access captured variables and shared state: authors must avoid unsafe sharing or synchronize it. `network: :queue` and `network: :pipe` select the channel transport; workers currently run as threads.

### Fan-in: merge multiple sources

```mermaid
flowchart LR
    a["orders: extract"] --> merge["collect: load"]
    b["refunds: extract"] --> merge
    merge -->|emit| result["etl.results"]
```

Give multiple tasks the same `to:` target. `collect` receives messages from both sources and uses `message.from` to identify the immediate sender. Arrival order is not guaranteed.

```ruby
etl = Rettle.new
etl.task(:extract, 'orders', to: 'collect') { |task| task.send({ id: 1 }) }
etl.task(:extract, 'refunds', to: 'collect') { |task| task.send({ id: 2 }) }
etl.task(:load, 'collect') do |task|
  task.each_recv { |message| task.emit([message.from, message[:id]]) }
end
etl.run
p etl.results.sort # => [["orders", 1], ["refunds", 2]]
```

### Worker pools: distribute and merge automatically

```mermaid
flowchart LR
    source["extract: 1 worker"] --> input["shared input"]
    input --> t1["transform worker 1"] & t2["transform worker 2"] & t3["transform worker 3"] & t4["transform worker 4"]
    t1 & t2 & t3 & t4 --> output["shared input"]
    output --> l1["load worker 1"] & l2["load worker 2"]
    l1 & l2 --> result["etl.results"]
```

`workers:` creates a pool for a task. Workers consume from the same input, so each message goes to one worker; their outputs automatically meet at the next task's shared input. The following 1 → 4 → 2 pipeline needs no worker-specific routing or manual merge. Rettle closes the downstream input when all upstream workers finish.

```ruby
etl = Rettle.new
etl.task(:extract, 'source', workers: 1) do |task|
  (1..8).each { |value| task.send(value) }
end
etl.task(:transform, 'double', workers: 4) do |task|
  task.each_recv { |message| task.send(message.raw * 2) }
end
etl.task(:load, 'collect', workers: 2) do |task|
  task.each_recv { |message| task.emit(message.raw) }
end
etl.run
p etl.results.sort # => [2, 4, 6, 8, 10, 12, 14, 16]
```

Use `workers: :cpu` instead of a number to set the pool size to the available CPU count at definition time. Workers currently run as threads; `network: :queue` and `network: :pipe` select the transport.

### Other features

- **Messages and provenance**: `each_recv` yields a `Rettle::Message` that delegates payload methods and provides `from`, `origin`, `hops`, `raw`, and metadata. Forwarding a message preserves its lineage.
- **Validation**: Before starting workers, `run` validates the graph for duplicate or missing task names, cycles, and disconnected graphs.
- **Results and parameters**: `params:` supplies copied, frozen task configuration; `task.emit` collects results in `etl.results`. Sent values and results must support `Marshal`.
- **Monitoring**: `on_start`, `on_finish`, and `on_error` register lifecycle callbacks; reporters collect worker metrics and message transit timings. A logger or reporter can be passed to `run`.
- **Failure handling**: A worker failure stops the remaining workers and propagates the error to the caller.

Ruby blocks can capture outer variables. Authors must synchronize shared mutable state when needed.

### Task helpers

Extract tasks can download files, and load tasks can process received items in batches:

```ruby
etl = Rettle.new
etl.task(:extract, 'download') do |task|
  task.download(url: 'https://example.com/data.csv', dir: '/tmp/data').each do |path|
    task.send(path)
  end
end
etl.task(:load, 'save') do |task|
  task.export(size: 1000) { |batch| puts batch }
end
etl.run
```
