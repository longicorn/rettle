# Architecture Decision Record (ADR) - Rettle Logger Subsystem

[日本語 (Japanese)](adr.ja.md)

* **Status**: Accepted
* **Date**: 2026-11-21 (Updated: 2026-11-30)
* **Deciders**: Rettle Engineering
* **Related Documents**: [Product Requirements Document (PRD)](prd.md), [Framework ADRs (`docs/adr.md`)](../adr.md), [Task ADRs (`docs/task/adr.md`)](../task/adr.md), [Network ADRs (`docs/network/adr.md`)](../network/adr.md), [Message ADRs (`docs/message/adr.md`)](../message/adr.md)

---

## 1. Context and Problem Statement

Rettle is a lightweight, concurrent ETL framework in Ruby that coordinates streaming data pipelines across independent execution threads. With the introduction of declarative DSL definitions (`Rettle.new`), ahead-of-time DAG topology resolution, horizontal scaling via task worker pools (`workers: N`), and transparent message wrapping (`Rettle::Message`), operational visibility into pipeline execution is critical.

Historically, execution diagnostics, task monitoring, and uncaught exceptions relied on ad-hoc standard output prints (`puts`, `p`). This presented several operational limitations:
1. **Lack of Centralized Host Integration**: Modern Ruby and Rails batch applications (e.g., ActiveJob / Solid Queue runners) rely on unified logging infrastructure (`Rails.logger`, Syslog, Logstash, Datadog). Hardcoded stdout outputs cannot be captured, routed, or silenced by the host application.
2. **Missing Multi-Worker Concurrency Context**: Tasks execute concurrently across threads, and tasks configured with worker pools (`workers: N`) run multiple competing consumer threads for the same logical stage. Unattributed log messages lacked task identifiers and worker pool indices, making it impossible to diagnose race conditions, trace item flows, or isolate specific worker failures.
3. **No Log Level Control**: Diagnostic outputs could not be suppressed in production or elevated to debug mode without modifying framework source code.
4. **Task Isolation Violation Risk**: Logging mechanisms must not encourage tasks to reference enclosing pipeline instances or outer execution state.

Rettle requires a formal, thread-safe, worker-aware, and framework-agnostic logging subsystem that standardizes internal framework diagnostics and exposes an ergonomic API for task authors.

---

## 2. Decision Drivers

* **Zero External Dependencies**: Must operate using only the Ruby standard library (`logger`) without adding gem dependencies (e.g., ActiveSupport).
* **Framework Agnosticism & Interoperability**: Must work out of the box in standalone Ruby scripts while integrating seamlessly with host application loggers such as `Rails.logger`.
* **Ergonomic Task Authoring & Task Isolation**: Task definitions can use `task.logger` without capturing the outer pipeline; authors remain responsible for any external state they use.
* **Worker-Aware Contextual Observability**: Log lines emitted from tasks must automatically capture task metadata (`type` and `name`) and worker index (`worker_index`) to simplify log analysis across concurrent threads and competing consumer pools.
* **Message Metadata Observability**: Must cleanly support inspecting `Rettle::Message` attributes (`data.from`, `data.hops`) alongside raw payloads.
* **Thread Safety & Performance**: Logging operations must not corrupt log output, leak memory, or degrade pipeline throughput under concurrent multi-worker load.

---

## 3. Considered Options

* **Option 1: Require `ActiveSupport::TaggedLogging`**
  * *Pros*: Native tagging mechanisms, standard in the Rails ecosystem.
  * *Cons*: Adds a hard dependency on ActiveSupport, violating Rettle's zero-external-dependency principle.
* **Option 2: Dynamic Thread-Local Context Tagging (`Thread.current[:rettle_worker_context]`)**
  * *Pros*: Avoids passing context wrappers into task blocks.
  * *Cons*: Fragile across fiber/thread schedulers, risks thread-local state leakage in long-lived thread pools (e.g., Solid Queue workers), and incurs dynamic hash lookup overhead on every log invocation.
* **Option 3: Worker-Scoped Contextual Proxy Wrapper (`TaskLoggerProxy`) with Dual-Mode Interface**
  * *Pros*: Zero gem dependencies, automatic context tagging (`[Rettle][<type>:<name>#<worker_index>]`), supports both concise shorthand (`task.logger("msg")`) and method chaining (`task.logger.info("msg")`), thread-safe, precomputes immutable prefix strings upon worker initialization, and transparently duck-types against any standard `Logger` compliant instance without thread-local pollution.
  * *Cons*: Introduces a lightweight proxy object per worker context.

---

## 4. Decision Outcome

Chosen Option: **Option 3: Worker-Scoped Contextual Proxy Wrapper (`TaskLoggerProxy`) with Dual-Mode Interface**.

### 4.1 Configuration Hierarchy and Resolution

Logger configuration is resolved through a three-tier hierarchy:
1. **Instance Override**: Passed via `pipeline.run(logger: custom_logger)`.
2. **Global Default**: Set on the top-level module via `Rettle.logger = custom_logger`.
3. **Fallback Default**: A lazily initialized standard Ruby `Logger` writing to `$stdout` at `Logger::INFO`.

```ruby
module Rettle
  class << self
    attr_accessor :logger

    def default_logger
      @default_logger ||= Logger.new($stdout).tap do |l|
        l.level = Logger::INFO
      end
    end
  end
end
```

Inside an ETL pipeline instance (`Rettle#initialize`), the resolved logger is determined as:
```ruby
@logger = options[:logger] || Rettle.logger || Rettle.default_logger
```

### 4.2 Dual-Mode Task Logging Interface (`Task#logger`)

Within a task definition block, `task.logger` supports both direct message shorthand and standard level-based method chaining:

1. **Shorthand Invocation**:
   ```ruby
   task.logger("Processing record chunk", level: :info)
   # Defaults to :info if level is omitted:
   task.logger("Fetching remote records")
   ```
2. **Method Chaining Invocation**:
   ```ruby
   task.logger.debug("Received payload chunk of 1024 bytes")
   task.logger.info("Processed 500 items")
   task.logger.warn("Transient network retry attempted")
   task.logger.error("Failed to process record id=42")
   task.logger.fatal("Fatal unrecoverable condition")
   ```

### 4.3 Worker Context Tagging & `TaskLoggerProxy` Architecture

To provide clear observability across concurrent tasks and worker pools (`workers: N`), `TaskLoggerProxy` pre-formats an immutable prefix during worker execution context instantiation:
* **Single-worker task** (`workers: 1` or `worker_index: nil`):
  `[Rettle][<type>:<name>]`
* **Multi-worker task pool** (`workers: N`, `worker_index: 0..N-1`):
  `[Rettle][<type>:<name>#<worker_index>]`

```ruby
class TaskLoggerProxy
  LEVELS = %i[debug info warn error fatal unknown].freeze

  attr_reader :target_logger, :prefix

  def initialize(target_logger, type:, name:, worker_index: nil)
    @target_logger = target_logger
    @prefix = if worker_index
                "[Rettle][#{type}:#{name}##{worker_index}]"
              else
                "[Rettle][#{type}:#{name}]"
              end.freeze
  end

  LEVELS.each do |level|
    define_method(level) do |progname_or_msg = nil, &block|
      if block
        @target_logger.public_send(level) { "#{@prefix} #{block.call}" }
      elsif progname_or_msg
        @target_logger.public_send(level) { "#{@prefix} #{progname_or_msg}" }
      end
    end
  end

  def level
    @target_logger.level
  end

  def level=(val)
    @target_logger.level = val
  end
end
```

Inside the task worker execution context:
```ruby
class Task
  def logger(message = nil, level: :info, &block)
    @logger_proxy ||= TaskLoggerProxy.new(
      pipeline.logger,
      type: @type,
      name: @name,
      worker_index: @worker_index
    )

    if message || block
      @logger_proxy.public_send(level, message, &block)
    else
      @logger_proxy
    end
  end
end
```

### 4.4 Observability with `Rettle::Message` & Task Isolation

Task blocks can log through `task` without referencing outer pipeline instances:
* When consuming messages wrapped in `Rettle::Message`, authors can inspect message provenance directly within log messages:
  ```ruby
  etl.task :transform, 'enrich', workers: 2, to: 'sink' do |task|
    task.each_recv do |data|
      task.logger.info("Processed item #{data[:id]} from #{data.from} (lineage: #{data.hops.join('->')})")
      task.send(data)
    end
  end
  ```
* Sample contextual output:
  ```text
  I, [2026-11-21T16:30:00.000000 #12345]  INFO -- : [Rettle][extract:source_api] Fetching raw items from upstream API...
  I, [2026-11-21T16:30:00.005000 #12345]  INFO -- : [Rettle][transform:enrich#0] Processed item 101 from source_api (lineage: source_api)
  I, [2026-11-21T16:30:00.008000 #12345]  INFO -- : [Rettle][transform:enrich#1] Processed item 102 from source_api (lineage: source_api)
  I, [2026-11-21T16:30:05.012000 #12345]  INFO -- : [Rettle][load:sink] Persisted item 101
  ```

### 4.5 Concurrency and Thread Safety

* **I/O Synchronization**: Ruby's standard `Logger` synchronizes log writes internally using mutex locks. Delegating directly to the underlying logger preserves thread safety.
* **Stateless Delegation**: `TaskLoggerProxy` maintains immutable references to the target logger and precomputed frozen prefix string. Multiple concurrent workers pulling from the same channel execute independently without shared mutable proxy state.
* **Zero Thread-Local Pollution**: Worker context is tied explicitly to the `Task` / worker execution instance passed into the task block, avoiding fiber/thread-local leaks in persistent worker environments (e.g. Solid Queue).

### 4.6 Replacement of Framework Diagnostics

All existing instances of `puts` and `p` across Rettle core are replaced with structured logger invocations:
* **`DEBUG`**: Ahead-of-time DAG topology validation, channel buffer allocation, task worker thread spawning (`Spawning worker #0 for transform:enrich`), and individual channel EOF tracking.
* **`INFO`**: Pipeline execution start, worker pool dispatch confirmation, coordinated pipeline EOF termination, and pipeline completion summary.
* **`WARN`**: Watchdog activation and termination notices sent to sibling task worker threads.
* **`ERROR`**: Uncaught exceptions in task worker threads, formatted with worker attribution, exception class, message, and backtraces:
  ```ruby
  logger.error("Task failed: #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
  ```

---

## 5. Consequences and Trade-offs

### Positive
* **Seamless Rails Integration**: Setting `Rettle.logger = Rails.logger` directs all ETL framework and task logs to standard Rails logging destinations without friction.
* **Unified Observability**: All logs generated by concurrent tasks and worker pools are automatically tagged with task and worker index context (`[Rettle][<type>:<name>#<worker_index>]`), clarifying multi-threaded trace outputs.
* **Zero Dependency Overhead**: Retains pure standard library compatibility with zero external gems.
* **Lazy Evaluation Support**: Passing blocks (`task.logger.debug { expensive_inspection }`) avoids string allocation overhead when debug logging is disabled.
* **Precomputed Prefix Efficiency**: `@prefix` is pre-formatted once upon worker initialization, eliminating string interpolation overhead on high-frequency log operations.

### Negative / Considerations
* **Proxy Allocation**: Allocates a single `TaskLoggerProxy` instance per task worker. Because workers are long-lived throughout pipeline execution, memory overhead is negligible.
* **Logger Duck Typing**: Custom logger implementations must conform to standard Ruby `Logger` conventions (`debug`, `info`, `warn`, `error`, `fatal`). Non-standard loggers may require a minor adapter.

---

## 6. References

* **Subsystem Requirements**: [docs/logger/prd.md](prd.md)
* **Framework Architecture Decisions**: [docs/adr.md](../adr.md) (ADR-005, ADR-006, ADR-007)
* **Task Subsystem ADR**: [docs/task/adr.md](../task/adr.md)
* **Network Subsystem ADR**: [docs/network/adr.md](../network/adr.md)
* **Message Subsystem ADR**: [docs/message/adr.md](../message/adr.md)
