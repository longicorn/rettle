# Architecture Decision Record (ADR) - Rettle Report Subsystem

[日本語 (Japanese)](adr.ja.md)

* **Status**: Accepted
* **Date**: 2026-11-21 (Updated: 2026-11-30)
* **Deciders**: Rettle Engineering
* **Related Documents**: [Product Requirements Document (PRD)](prd.md), [Framework ADRs (`docs/adr.md`)](../adr.md), [Task ADRs (`docs/task/adr.md`)](../task/adr.md), [Network ADRs (`docs/network/adr.md`)](../network/adr.md), [Message ADRs (`docs/message/adr.md`)](../message/adr.md), [Logger ADRs (`docs/logger/adr.md`)](../logger/adr.md)

---

## 1. Context and Problem Statement

Rettle is a concurrent, multi-threaded ETL framework in Ruby designed for robust batch data processing. With the evolution toward declarative pipeline definitions (`Rettle.new`), ahead-of-time DAG topology resolution, horizontal concurrency scaling via task worker pools (`workers: N`), and transparent message wrapping (`Rettle::Message`), operational visibility, execution provenance, and structured auditability are critical requirements.

In production environments (such as Rails applications powered by ActiveJob / Solid Queue), engineering teams need structured execution evidence, operational metrics, and audit trails. Historically, execution visibility was limited to:
1. High-frequency textual logging via `Rettle.logger` (governed by the Logger subsystem).
2. Ad-hoc in-memory task inspections.

Standard loggers are optimized for streaming textual diagnostics, not structured execution queries, job-level provenance, or persistence into relational databases. Operating without a dedicated reporting layer introduced several architectural risks:
* **No Unified Execution Audit**: Lack of standardized records showing when pipelines, constituent tasks, and concurrent worker pools started, completed, or failed, along with their duration and error backtraces.
* **Missing Data Provenance & Lineage**: Inability to systematically trace data extraction origins (e.g., source URLs, ETags, download byte sizes, checksums) or multi-hop routing paths across DAG stages.
* **Worker Pool Metrics Contention & Aggregation Complexity**: Horizontally scaled tasks (`workers: N`) run multiple competing consumer threads for the same logical stage. Without a unified aggregation architecture, accumulating per-worker statistics and determining overall task completion becomes error-prone.
* **Database Contention & Connection Pool Exhaustion**: Directly persisting audit records from multiple concurrent task worker threads into a relational database creates tight coupling to `ActiveRecord`, exhausts database connection pools, and introduces I/O latency that stalls data streaming pipelines.

Rettle requires an architecturally sound, pluggable reporting framework that decouples task execution from database persistence, cleanly aggregates worker pool metrics, tracks message lineage, and maintains zero mandatory external gem dependencies in Rettle core.

---

## 2. Decision Drivers

* **Zero Mandatory Dependencies**: Core Rettle must not require `activerecord`, `activesupport`, or Rails gems. Database persistence must be an opt-in integration via duck typing and standard interfaces.
* **Pluggable Reporter Pattern**: Support multiple reporting backends—defaulting to structured output via `Rettle.logger`, enabling persistence to ActiveRecord models when configured, and supporting user-injected custom reporters.
* **I/O Decoupling & Non-Blocking Persistence**: Database writes must never stall concurrent ETL processing threads. Persistence operations must be offloaded to a dedicated background writer thread.
* **Connection Pool Optimization**: Regardless of the number of concurrent tasks or scaled worker threads (e.g., `workers: 32`), database connection leases must be restricted to a single dedicated writer thread executing within `ActiveRecord::Base.connection_pool.with_connection`.
* **Task Worker Pool Aggregation**: Automatically coordinate worker pool lifecycles, ensuring a task is marked complete only when all workers finish and drain their input channels, while safely aggregating per-worker `task.report` metrics into coherent task-level summaries.
* **Message Lineage & Latency Tracking**: Leverage transparent message wrappers (`Rettle::Message`) to audit message origin (`message.from`), multi-hop routing hops (`message.hops`), and stage-to-stage transit latencies.
* **Declarative DSL & Task Reporting**: Task blocks can use `task.report(metrics)` without referring to pipeline topology. Authors are responsible for any external state they access.
* **Fail-Safe Reliability & Bounded Flush**: Reporter exceptions are logged without aborting the pipeline. Flush waits up to its timeout; queue overflow, persistence errors and timeouts can lose events.

---

## 3. Considered Options

* **Option 1: Synchronous Direct Persistence within Task Threads**
  * *Pros*: Simple implementation; events are written immediately at the moment they occur.
  * *Cons*: Every task worker thread acquires database connections from the pool, causing acute connection contention and pool exhaustion under worker pools (`workers: N`). Database write latency directly degrades ETL streaming throughput.
* **Option 2: External Event Bus / PubSub Middleware (e.g., ActiveSupport::Notifications / dry-events)**
  * *Pros*: Highly decoupled pub/sub architecture.
  * *Cons*: Requires external gems or heavyweight subscription machinery. Still requires a dedicated persistence consumer to prevent synchronous I/O blocking.
* **Option 3: Pluggable Reporter Pattern with Dedicated Async Writer Thread (`Thread::Queue`) and Task Worker Aggregators**
  * *Pros*:
    * Pure Ruby standard library implementation (`Thread::Queue`, `Thread`) with zero external gems.
    * Completely isolates ETL processing and worker threads from database I/O latency.
    * Restricts ActiveRecord connection usage to a single managed writer thread, regardless of pipeline concurrency.
    * Safely aggregates multi-worker metrics and coordinates pool lifecycles.
    * A bounded `reporter.flush` wait gives pending events time to persist, without guaranteeing delivery.
    * Configurable mode (`config.report_async = true/false`) supports both asynchronous production execution and deterministic synchronous test environments.
  * *Cons*: Requires thread lifecycle, queue capacity, and graceful flush management.

---

## 4. Decision Outcome

Chosen Option: **Option 3: Pluggable Reporter Pattern with Dedicated Async Writer Thread and Task Worker Aggregators**.

### 4.1 Subsystem Architecture & Reporter Hierarchy

The subsystem consists of four core components:
1. **Reporter Interface (`Rettle::Reporter::Base`)**: Defines the event notification contracts.
2. **Reporter Implementations**:
   * `Rettle::Reporter::LoggerReporter`: Default fallback emitting structured log entries via `Rettle.logger`.
   * `Rettle::Reporter::ActiveRecordReporter`: Persists events to an ActiveRecord model using dynamic schema reflection.
   * Custom user reporters adhering to `Rettle::Reporter::Base`.
3. **Async Writer Engine (`Rettle::Reporter::AsyncWriter`)**: In-memory queue and background thread managing asynchronous execution, queue backpressure, and graceful flushing.
4. **Task Worker Aggregator**: Thread-safe proxy tracking worker pool lifecycles and aggregating per-worker `task.report` metrics into unified task statistics.

```
+---------------------------------------------------------------------------------------+
|                                    Rettle Pipeline                                    |
|                                                                                       |
|  [Extract Task]          [Transform Task (workers: 2)]             [Load Task]        |
|    Worker #0                 Worker #0        Worker #1              Worker #0        |
|     Thread 1                  Thread 2         Thread 3               Thread 4        |
|        |                          \               /                      |            |
|        |                           v             v                       |            |
|        |                 [Task Worker Metrics Aggregator]                |            |
|        |                                  |                              |            |
|        +----------------------------------+------------------------------+            |
|                                           |                                           |
|                                           v                                           |
|                                Rettle::Reporter::Base                                 |
+-------------------------------------------+-------------------------------------------+
                                            |
                    +-----------------------+-----------------------+
                    |                                               |
                    v (default)                                     v (when report_model set)
+-----------------------------------+               +-----------------------------------+
|  LoggerReporter                   |               | ActiveRecordReporter              |
|  (Rettle.logger)                  |               |  +-----------------------------+  |
+-----------------------------------+               |  | Thread::Queue (Event Buffer)|  |
                                                    |  +--------------+--------------+  |
                                                    |                 |                 |
                                                    |                 v                 |
                                                    |  +-----------------------------+  |
                                                    |  | Dedicated Writer Thread     |  |
                                                    |  | (Single connection lease)   |  |
                                                    |  +--------------+--------------+  |
                                                    |                 |                 |
                                                    +-----------------+-----------------+
                                                                      |
                                                                      v
                                                           +--------------------+
                                                           | Application DB     |
                                                           | (report_model table|
                                                           +--------------------+
```

### 4.2 Dedicated Async Writer (`AsyncWriter`) & Connection Pool Protection

When `report_async` is enabled (default: `true`), `ActiveRecordReporter` offloads write operations through an internal `AsyncWriter`:

1. **Queue Buffering (`Thread::Queue`)**:
   * Emitted events (`pipeline_start`, `task_finish`, etc.) are converted into normalized payload hashes and pushed to a thread-safe `Thread::Queue`.
   * Pushing to `Thread::Queue` is non-blocking and incurs negligible sub-microsecond overhead on ETL task threads.
2. **Dedicated Consumer Thread**:
   * A single daemon background thread pops events from the queue and persists them to the configured ActiveRecord model.
   * Persistence calls execute inside `ActiveRecord::Base.connection_pool.with_connection { ... }`, ensuring connection leases are acquired only during persistence and returned immediately.
   * Even under heavy load with multiple horizontally scaled tasks (e.g., 32 workers), exactly **one** database connection is used for reporting.
3. **Graceful Flush Protocol (`#flush(timeout: 5)`)**:
   * When `pipeline_finished` or `pipeline_failed` triggers, the pipeline invokes `reporter.flush(timeout: 5)`.
   * The flush method waits for pending events up to the timeout. A run-owned reporter is then closed; externally supplied reporters remain reusable and their owner closes them.
4. **Queue Overflow & Backpressure**:
   * To prevent memory leaks during extended database outages, the queue enforces a configurable maximum capacity (`max_queue_size: 1000`).
   * When full, the incoming event is dropped and a warning is logged.
5. **Synchronous Mode Toggle**:
   * In test suites or debugging environments where immediate database inspection is required, users can configure `config.report_async = false` to execute persistence synchronously.

### 4.3 Task Worker Pool Observability & Thread-Safe Metrics Aggregation

With the introduction of task worker pools (`workers: N` or `workers: :cpu`):

1. **Lifecycle Coordination**:
   * The framework records initial task kickoff and tracks individual worker startup via worker indices (`worker_index`).
   * A task is marked as completed (`#report_task_finish`) only when **all workers** in the pool have exited and drained their input channels.
2. **Thread-Safe Metrics Accumulation**:
   * Each concurrent worker thread calls `task.report(key => val)`.
   * The task proxy maintains thread-safe accumulators protected by mutex synchronization:
     * Numeric metrics (e.g., `records_processed`, `bytes_written`) are atomically summed across workers into a top-level aggregate.
     * Complex or non-numeric metrics are grouped by worker index into `worker_metrics: { 0 => {...}, 1 => {...} }`.
   * Upon task pool termination, the consolidated metrics hash is passed to `#report_task_finish`.

### 4.4 Message Lineage & Latency Tracking Architecture

With transparent message wrapping (`Rettle::Message` via `SimpleDelegator`):

1. **Provenance Metadata Extraction**:
   * Every message transparently encapsulates creation timestamp (`message.timestamp`), immediate sender (`message.from`), original sender (`message.origin`), and hop history (`message.hops`).
2. **Automated Stage Latency**:
   * Downstream tasks can automatically calculate transit latency:
     `transit_duration = Time.now - message.sent_at`.
   * Tasks can record minimum, maximum, and average message transit latency in their report metrics to detect pipeline bottlenecks.
3. **Fan-In / Source Distribution Auditing**:
   * When multiple upstream tasks fan in to a single downstream task, the downstream task can automatically count received messages segmented by `message.from` (e.g., `sources: { task_a: 1200, task_b: 800 }`), providing verifiable audit evidence of multi-source data merging.

### 4.5 Reporter Contract & Event Types

`Rettle::Reporter::Base` defines the standard interface:

```ruby
module Rettle
  module Reporter
    class Base
      def report_pipeline_start(execution_id, context = {})
        raise NotImplementedError
      end

      def report_pipeline_finish(execution_id, status, error: nil)
        raise NotImplementedError
      end

      def report_task_start(execution_id, task_type, task_name, started_at)
        raise NotImplementedError
      end

      def report_task_finish(execution_id, task_name, status, finished_at, duration, metrics: {}, error: nil)
        raise NotImplementedError
      end

      def report_task_event(execution_id, task_name, event_data)
        raise NotImplementedError
      end

      def flush(timeout: 5)
        # Default no-op for synchronous reporters
      end
    end
  end
end
```

### 4.6 Ergonomic Task API (`task.report`) & Downloader Integration

* **Task-Isolated Explicit Reporting**:
  ```ruby
  etl.task :extract, 'fetch_users', to: 'process_users' do |task|
    fetched_count = 1500
    task.report(records: fetched_count, source: "api_v2")
  end
  ```
  `task.report` accumulates key-value metrics on the worker-scoped task instance. Upon task completion, accumulated metrics are merged into `#report_task_finish`.
* **Automated Downloader Provenance**:
  Built-in download routines automatically record:
  * `download_url`: Target URI.
  * `download_etag`: HTTP ETag response header if available.
  * `download_bytes`: Downloaded file byte size.

### 4.7 Configuration Resolution Hierarchy

The active reporter is resolved during `Rettle#initialize`:
1. `options[:reporter]`: Explicit instance supplied to pipeline constructor.
2. `Rettle.configuration.reporter`: Global custom reporter instance.
3. `Rettle.configuration.report_model`: When an ActiveRecord model class is configured, initializes `Rettle::Reporter::ActiveRecordReporter.new(model, async: Rettle.configuration.report_async)`.
4. Fallback Default: `Rettle::Reporter::LoggerReporter.new(Rettle.logger)`.

```ruby
Rettle.configure do |config|
  config.report_model = BatchJobExecution
  config.report_async = true # Default is true
end
```

### 4.8 Schema Flexibility & Duck Typing

`ActiveRecordReporter` does not mandate a rigid database migration. It maps reported data to attributes present on the configured model via reflection (`column_names` / `has_attribute?`):
* Standard mapped fields: `execution_id`, `task_name`, `task_type`, `status`, `started_at`, `finished_at`, `duration_seconds`, `error_message`, `error_backtrace`.
* Unmapped or domain-specific fields are saved to a flexible JSON/JSONB column (such as `metrics`, `payload`, or `metadata`) if present on the target model.

### 4.9 Fail-Safe Execution

All persistence actions are guarded by exception handling:
```ruby
def persist_record(attributes)
  ActiveRecord::Base.connection_pool.with_connection do
    @model.create!(attributes)
  end
rescue StandardError => e
  Rettle.logger.error("[Rettle][Report] Failed to persist report record: #{e.class}: #{e.message}")
end
```
Reporter failures are logged but never interrupt or abort pipeline execution.

---

## 5. Consequences and Trade-offs

### Positive
* **High ETL Throughput**: Dedicated async writer thread ensures database operations add zero latency to concurrent data processing and worker pool threads.
* **Connection Conservation**: Uses at most one database connection regardless of how many concurrent tasks or workers execute in the pipeline.
* **Zero External Dependencies in Core**: Relies strictly on standard Ruby threads and queues. ActiveRecord integration is strictly optional.
* **Worker Pool Metrics Consolidation**: Seamlessly aggregates metrics across competing consumer workers (`workers: N`) while preserving detailed worker breakdowns.
* **End-to-End Lineage & Provenance**: First-class tracking of execution history, durations, download origins, and `Rettle::Message` transit latencies.
* **Testability**: Easily switched to synchronous mode (`report_async = false`) for automated tests.

### Negative / Considerations
* **Process Abrupt Termination**: In the event of an uncatchable process kill (`SIGKILL`), unwritten queue items may be lost. A bounded `#flush` can reduce loss on normal or rescued completion but does not guarantee delivery.
* **ActiveRecord Reflection Overhead**: Schema attribute checking is cached on initialization to minimize reflection overhead during event persistence.
