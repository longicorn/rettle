# Product Requirements Document (PRD) - Rettle Logger Subsystem

[日本語 (Japanese)](prd.ja.md)

## 1. Overview & Objectives

### 1.1 Overview
The Logger subsystem provides unified, configurable, and thread-safe logging for the Rettle ETL framework. It establishes a standard logging abstraction that integrates seamlessly with Ruby's standard `Logger` as well as application-level loggers (such as `Rails.logger`), replacing ad-hoc stdout/stderr outputs (`puts`, `p`) with structured, contextualized, and worker-aware logging.

### 1.2 Purpose & Context
In batch and ETL workflows (e.g., Rails batch infrastructure with ActiveJob / Solid Queue), jobs require observable and controllable logging. With the introduction of declarative DSL definitions (`Rettle.new`), ahead-of-time DAG topology wiring, horizontal concurrency via task worker pools (`workers: N`), and transparent message wrapping (`Rettle::Message`), logging must provide clear visibility into concurrent task workers, channel progression, and message lineage.

This subsystem accomplishes the following objectives:
* **Standardized Logging**: Replaces all hardcoded `puts` and `p` calls across Rettle with a configurable logger interface.
* **Framework Agnosticism**: Functions out of the box using Ruby's standard `Logger` without adding hard dependencies on Rails, while allowing simple injection of `Rails.logger` or custom logger instances.
* **Worker-Aware Task Observability**: Automatically tags log entries with task context (`type`, `name`, and `worker_index`) so that concurrent multi-threaded task execution and competing consumer distribution can be traced accurately.
* **Task Logging Interface**: Provides `task.logger` without requiring a captured pipeline reference. Ruby permits outer state capture, which authors must manage.
* **Developer-Friendly API**: Provides both an expressive shorthand (`task.logger("message")`) and standard level-based method access (`task.logger.info("message")`).

---

## 2. Target Users & Scope

### 2.1 Target Users
* **Ruby & Rails Developers**: Building background jobs and data pipelines that need unified logging matching application standards.
* **Operations & Reliability Engineers**: Monitoring concurrent batch runs, diagnosing worker pool exceptions, observing competing consumer loads, and streaming structured logs to external aggregators.

### 2.2 In Scope
* **Configuration Layer**:
  * Class-level global configuration (`Rettle.logger = ...`).
  * Instance-level configuration override (`pipeline.run(logger: ...)`).
  * Safe default fallback to `Logger.new($stdout)`.
* **Task Logging Interface (`Task#logger`)**:
  * Shorthand method invocation: `task.logger(message, level: :info)`.
  * Object accessor invocation: `task.logger.info(...)`, `task.logger.warn(...)`, `task.logger.error(...)`, `task.logger.debug(...)`.
  * Automatic prefixing with task and worker pool context: `[Rettle][<type>:<name>#<worker_index>] <message>` (or `[Rettle][<type>:<name>]` for single-worker tasks).
* **Message Observability Integration**:
  * Seamless compatibility with `Rettle::Message` metadata (e.g. logging `data.from` or `data.hops`).
* **Internal Framework Observability**:
  * Pipeline lifecycle logs (DAG topology resolution, channel allocation, worker pool thread dispatch, coordinated EOF propagation, pipeline completion).
  * Error and failure logs (task exception reporting with backtrace, watchdog cancellation triggers).
* **Compatibility & Duck Typing**:
  * Compatible with any logger conforming to the standard Ruby `Logger` interface (`debug`, `info`, `warn`, `error`, `fatal`).

### 2.3 Out of Scope
* Direct runtime dependencies on `ActiveSupport::Logger` or Rails gems (must remain framework-agnostic).
* Log persistence to dedicated database tables or remote endpoints within Rettle core (handled by configuring appropriate logger sinks or custom Logger implementations).
* Complex log formatting DSLs or third-party log parsing protocols.

---

## 3. Core Capabilities & Feature Map

| Capability | Feature | Behavior | Priority |
| :--- | :--- | :--- | :--- |
| **Global Logger Configuration** | `Rettle.logger = logger` | Sets the process-wide default logger instance | High |
| **Instance Logger Override** | `pipeline.run(logger: custom)` | Overrides the logger for a specific pipeline instance | High |
| **Default Fallback** | `Logger.new($stdout)` | Provides immediate, zero-configuration out-of-the-box logging | High |
| **Task Direct Log Shorthand** | `task.logger(msg, [level])` | Emits a contextual log message directly (default: `:info`) | High |
| **Task Logger Object Access** | `task.logger.info(msg)` | Proxies to the underlying logger with automatic task context | High |
| **Worker Context Tagging** | `[Rettle][<type>:<name>#<idx>]` | Prefixes task log messages with task type, name, and worker pool index | High |
| **Internal Event Logging** | Lifecycle & error logging | Logs DAG resolution, worker pool startup, EOF coordination, and exceptions | High |

---

## 4. Technical Design & Interface Specifications

### 4.1 Configuration Hierarchy & Resolution
The active logger for an ETL pipeline execution resolves according to the following precedence:
1. **Instance level**: `logger` passed to `pipeline.run(logger: ...)` if provided.
2. **Class level**: `Rettle.logger` if explicitly configured.
3. **Default**: A Ruby standard `Logger.new($stdout)` with default level `Logger::INFO`.

```ruby
# Application initialization (e.g., config/initializers/rettle.rb in Rails)
Rettle.logger = Rails.logger

# Individual pipeline override
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'fetch_records' do |task|
  task.logger.info("Extracting with custom logger")
end
pipeline.run(logger: custom_logger)
```

### 4.2 Task Context Logging (`Task#logger`)
Within a task definition block, `task.logger` serves as the primary logging entrypoint. Each worker has its own logger proxy; `task.logger` automatically includes the task's type, name, and worker pool index.

```ruby
etl = Rettle.new
etl.task :extract, 'source_api', to: 'enrich' do |task|
  task.logger("Fetching raw items from upstream API...")
  # Emits raw payload
  task.send({ id: 101, val: "abc" })
end

# Concurrent processing with worker pool
etl.task :transform, 'enrich', workers: 2, to: 'sink' do |task|
  task.each_recv do |data|
    # Accessing message metadata alongside payload
    task.logger.info("Received item #{data[:id]} from #{data.from} (lineage: #{data.hops.join('->')})")
    task.send(data)
  end
end

etl.task :load, 'sink' do |task|
  task.each_recv do |data|
    task.logger("Persisted item #{data[:id]}")
  end
end
```

#### Context Formatting & Worker Identification
When called from a task, the logger wrapper automatically prefixes the message with `[Rettle][<type>:<name>#<worker_index>]`:
* For tasks with `workers: 1` (default), the index may be omitted (`[Rettle][<type>:<name>]`) or displayed as `#0`.
* For tasks with `workers: N` (`N > 1`), `#<worker_index>` (0 to `N - 1`) is appended to disambiguate concurrent competing consumer workers.

```text
I, [2026-11-21T16:30:00.000000 #12345]  INFO -- : [Rettle][extract:source_api] Fetching raw items from upstream API...
I, [2026-11-21T16:30:00.005000 #12345]  INFO -- : [Rettle][transform:enrich#0] Received item 101 from source_api (lineage: source_api)
I, [2026-11-21T16:30:00.008000 #12345]  INFO -- : [Rettle][transform:enrich#1] Received item 102 from source_api (lineage: source_api)
W, [2026-11-21T16:30:05.000000 #12345]  WARN -- : [Rettle][transform:enrich#1] Upstream rate limit threshold nearing capacity
I, [2026-11-21T16:30:05.012000 #12345]  INFO -- : [Rettle][load:sink] Persisted item 101
```

#### Dual-Mode Invocation Contract
`Task#logger` supports both forms seamlessly:
* **Direct message shorthand**: When arguments are provided (`task.logger(message, level: :info)` or `task.logger(message, level = :info)`), it logs the message at the specified level directly.
* **Logger proxy accessor**: When called without arguments (`task.logger`), it returns a contextual logger proxy responding to standard logging methods (`debug`, `info`, `warn`, `error`, `fatal`).

### 4.3 Internal Framework Logging
The Rettle pipeline runtime uses the configured logger for framework operational events:
* **`DEBUG`**: Ahead-of-time DAG topology validation, channel wiring, worker pool thread initialization (`Spawning worker #0 for transform:enrich`), and individual channel EOF tracking.
* **`INFO`**: Pipeline execution start, worker pool dispatch confirmation, coordinated pipeline EOF termination, and execution completion summary.
* **`WARN`**: Watchdog activation and termination notices sent to sibling task worker threads.
* **`ERROR`**: Uncaught exceptions in task worker threads, including worker identification (`[Rettle][transform:enrich#1] Task worker failed`), exception class, message, and backtrace.

---

## 5. Non-Functional Requirements

### 5.1 Thread Safety & Multi-Worker Concurrency
* Tasks and worker pool threads run concurrently on independent Ruby `Thread` instances.
* All log writes must be thread-safe. Standard library `Logger` instances synchronize writes via mutexes; Rettle's contextual wrapper must not introduce shared mutable state across threads.

### 5.2 Performance & Overhead
* Log formatting and string concatenation should be evaluated lazily or kept minimal to avoid performance penalties during high-throughput ETL stream processing.
* Context prefixes should be cached per worker context rather than recomputed on every log call.

### 5.3 Zero External Dependencies
* The subsystem must rely solely on Ruby standard library components (`logger`). No external gems or framework dependencies may be introduced.

---

## 6. Success Criteria & Verification

* [ ] `Rettle.logger = ...` allows setting a class-level logger.
* [ ] `pipeline.run(logger: ...)` allows overriding the logger per instance.
* [ ] Default execution runs with `Logger.new($stdout)` when unconfigured.
* [ ] `task.logger("msg")` logs with default `:info` level and contextual prefix.
* [ ] Single-worker tasks format prefix as `[Rettle][<type>:<name>]`.
* [ ] Multi-worker tasks format prefix with worker index: `[Rettle][<type>:<name>#<worker_index>]`.
* [ ] `task.logger("msg", level: :warn)` and `task.logger.warn("msg")` output at the appropriate log levels with context.
* [ ] Uncaught task worker exceptions log with worker context and backtrace.
* [ ] All framework-level `puts` and `p` calls are eliminated and replaced with logger calls.
* [ ] Multi-threaded concurrent task logging does not interleave corrupted log lines or raise synchronization errors.
