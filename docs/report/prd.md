# Product Requirements Document (PRD) - Rettle Report Subsystem

[日本語 (Japanese)](prd.ja.md)

## 1. Overview & Objectives

### 1.1 Overview
The Report subsystem provides a structured, pluggable reporting and auditability framework for Rettle pipelines. Based on the Reporter pattern, it captures lifecycle events, operational milestones, execution provenance, task worker pool metrics, and message lineage tracking. It persists these records to an external database (e.g., via ActiveRecord in Rails environments) or falls back to structured log output via `Rettle::Logger`.

### 1.2 Purpose & Context
In automated batch processing infrastructures (such as ActiveJob and Solid Queue workflows within Rails applications), tracking the exact provenance and execution history of data pipelines is critical. Without a dedicated reporting subsystem, developers have no standardized mechanism to observe:
* When a pipeline, its constituent tasks, and individual concurrent workers started and finished.
* Where data was fetched from and with what metadata (e.g., source URL, ETag, file size, hash).
* Aggregated execution metrics and throughput across horizontally scaled task worker pools (`workers: N`).
* End-to-end data processing latency and multi-hop routing provenance carried across `Rettle::Message` envelopes.
* Execution results, throughput metrics, or failure diagnostics.

Unlike the `Logger` subsystem—which handles high-frequency, granular text logging—the `Report` subsystem focuses on **data provenance, execution evidence, and auditability**. It records milestone-level metadata, worker pool statistics, and lifecycle states so that operators and downstream systems can verify, query, and audit pipeline executions without parsing raw log streams.

---

## 2. Target Users & Scope

### 2.1 Target Users
* **Batch & Data Engineers**: Building reliable ETL pipelines that require formal audit trails, execution histories, worker pool throughput statistics, and operational monitoring.
* **Rails Application Developers**: Running background jobs with ActiveJob / Solid Queue who need seamless database persistence of ETL run histories and data lineage into custom execution tables.

### 2.2 In Scope
* **Reporter Pattern & Pluggable Backends**:
  * `Rettle::Reporter::Base`: Abstract interface defining report notification contracts.
  * `Rettle::Reporter::ActiveRecordReporter`: Persists execution reports to an ActiveRecord model/table via a dedicated background writer thread.
  * `Rettle::Reporter::LoggerReporter`: Default fallback that outputs structured lifecycle events and metrics to `Rettle.logger`.
* **Configuration Layer (`Rettle::Configuration`)**:
  * Global and instance-level configuration (`Rettle.configure` block, `Rettle::Configuration.new`).
  * Flexible specification of reporting targets (e.g., `config.report_model = JobExecutionHistory`, `config.report_async = true/false`).
* **Declarative DSL Integration (`Rettle.new`)**:
  * Seamless reporting across declarative task definitions (`etl.task(:extract, 'name', to: ...)`).
  * Task reporting API: Task blocks can call `task.report(...)` without referencing pipeline topology. External-state safety remains the author’s responsibility.
* **Task Worker Pool Observability (`workers: N`)**:
  * Lifecycle tracking across concurrent worker pools: Individual worker lifecycles (`worker_index`) and unified task-level completion when all workers terminate.
  * Thread-safe metric accumulation: Merging individual worker reports into coherent task-level aggregates (e.g., total records processed) while preserving per-worker breakdown (`worker_metrics`).
  * Dedicated single-thread database persistence ensuring database connection pool conservation regardless of worker pool concurrency.
* **Message Lineage & Latency Tracking (`Rettle::Message`)**:
  * Ingestion and propagation audit: Capturing message lineage hops (`message.hops`), source task identifiers (`message.from`), and ingestion timestamps (`message.timestamp`).
  * End-to-end and stage-by-stage pipeline latency tracking for auditing throughput bottlenecks and SLA compliance.
* **Automated Framework Reporting (Lifecycle Hooks)**:
  * Pipeline lifecycle: `pipeline_started`, `pipeline_finished`, `pipeline_failed`.
  * Task lifecycle: `task_started`, `task_finished`, `task_failed`.
  * Automatic capture of task duration, timestamps, status, and failure exceptions.
  * Built-in routine provenance: Download operations automatically record source URI, ETag, file size, and checksums.
* **Explicit User Reporting API (`task.report`)**:
  * Intuitive interface (`task.report(metrics = {}, **metadata)`) for tasks to record milestone data, processed records, and domain-specific evidence.
* **Execution Identity & Context**:
  * Unique `execution_id` generated per pipeline run.
  * External execution context propagation (e.g., `job_id`, `queue_name`, parameters) attached to all report records.

### 2.3 Out of Scope
* High-frequency per-row text logging (delegated to the `Logger` subsystem).
* Hard gem dependencies on `activerecord` in Rettle core (ActiveRecord integration relies on duck typing and optional adapters).
* Pre-packaged database migrations or fixed table schemas (Rettle provides schema-flexible mapping to accommodate host application requirements).
* In-line distributed tracing backend integration (OpenTelemetry/Jaeger exporters are out of scope for core; external adapters may implement `Rettle::Reporter::Base`).

---

## 3. Core Capabilities & Feature Map

| Capability | Feature | Behavior | Priority |
| :--- | :--- | :--- | :--- |
| **Reporter Abstraction** | `Rettle::Reporter::Base` | Base interface for dispatching report events | High |
| **Default Log Reporter** | `Rettle::Reporter::LoggerReporter` | Emits structured lifecycle and metric events via `Rettle.logger` when no DB model is set | High |
| **ActiveRecord Reporter** | `Rettle::Reporter::ActiveRecordReporter` | Persists reports to the configured ActiveRecord model via an asynchronous background thread | High |
| **Configuration Integration** | `Rettle.configure` / `Rettle::Configuration` | Manages global/instance settings including `report_model` and `report_async` | High |
| **Declarative DSL Support** | `Rettle.new` / `etl.task` | Binds reporting mechanisms seamlessly to declarative task definitions without outer `etl` coupling | High |
| **Worker Pool Aggregation** | `workers: N` metric aggregation | Aggregates per-worker `task.report` metrics into unified task statistics alongside worker-level details | High |
| **Message Lineage Tracking** | `Rettle::Message` audit | Gathers upstream origin (`from`), hop lineage (`lineage`), and timestamp metrics for latency reporting | High |
| **Automatic Lifecycle Reports** | Pipeline & Task lifecycle hooks | Automatically emits started, finished, and failed events with timestamps and errors | High |
| **Data Fetch Provenance** | Downloader integration | Automatically records download metadata (source URL, content length, ETag, checksum) | High |
| **Explicit Task Reporting** | `task.report(data)` | Allows user tasks to record custom metrics, processed counts, and milestone evidence | High |
| **Execution Context Propagation** | `pipeline.run(context: {...})` | Propagates external identifiers (e.g., `job_id`, `queue_name`) to all task reports | Medium |
| **Custom Reporter Injection** | `config.reporter = CustomReporter.new` | Enables users to provide completely custom reporting sinks (e.g., Webhooks, StatsD, OpenTelemetry) | Medium |

---

## 4. Architectural & Design Decisions

### 4.1 Reporter Pattern Architecture & Event Contracts
* The framework maintains an active reporter instance (`@reporter`) resolved from configuration:
  * If a `report_model` is specified, an `ActiveRecordReporter` instance is initialized.
  * If an explicit `reporter` instance is supplied, that instance is used.
  * Otherwise, a `LoggerReporter` instance is utilized by default.
* Core event dispatch contract (`Rettle::Reporter::Base`):
  * `#report_pipeline_start(execution_id, context)`
  * `#report_pipeline_finish(execution_id, status, error: nil)`
  * `#report_task_start(execution_id, task_type, task_name, started_at)`
  * `#report_task_finish(execution_id, task_name, status, finished_at, duration, metrics: {}, error: nil)`
  * `#report_task_event(execution_id, task_name, event_data)`
  * `#flush(timeout: 5)`

### 4.2 Task Worker Pool Lifecycle & Metrics Aggregation
When a task is configured with horizontal concurrency scaling (`workers: N`):
1. **Lifecycle Tracking**:
   * The framework records initial task kickoff and individual worker initialization.
   * A task is officially marked as completed (`#report_task_finish`) only when **all workers** in the pool have exited and drained their input channels.
2. **Thread-Safe Metrics Accumulation**:
   * Each concurrent worker thread calls `task.report(key => val)`.
   * The task proxy maintains thread-safe accumulators:
     * Numeric metrics (e.g., `records_processed`, `bytes_written`) are atomically summed across workers into a top-level aggregate.
     * Complex or non-numeric metrics are grouped by worker index into `worker_metrics: { 0 => {...}, 1 => {...} }`.
   * Upon task pool termination, the aggregated metrics hash is reported to `#report_task_finish`.
3. **Database Connection Safety**:
   * Even when a task runs 32 concurrent workers (`workers: 32`), worker threads do not interact with ActiveRecord or hold database connections. Events are enqueued to `AsyncWriter`, which executes database writes via a single dedicated thread.

### 4.3 Message Lineage & Latency Tracking
With the introduction of `Rettle::Message`:
1. **Provenance Metadata**:
   * Each message exposes its creation time (`timestamp`), immediate sender (`from`), original sender (`origin`), and hop history (`hops`).
2. **Automated Stage Latency**:
   * In transform or load tasks, the framework can automatically calculate transit duration:
     `transit_duration = Time.now - message.sent_at`.
   * Tasks can record minimum, maximum, and average message transit latency in their report metrics.
3. **Fan-In / Source Distribution**:
   * When multiple upstream tasks fan in to a single downstream task, the downstream task can automatically count received messages segmented by `message.from` (e.g., `sources: { task_a: 1200, task_b: 800 }`), providing verifiable audit evidence of multi-source data merging.

### 4.4 Explicit Reporting via `task.report`
* `task.report` is designed for **evidence capture**, not streaming log output:
  * When invoked (e.g., `task.report(records: 1500, source_etag: "abc")`), it updates the internal metrics state of the task worker.
  * Upon task completion, accumulated metrics are automatically passed to `#report_task_finish`. Automatic receive statistics use `:transit` and `:end_to_end`; when present they take precedence over custom metrics with the same keys.
  * Direct intermediate events can also be forwarded to `#report_task_event` if immediate milestone capture is required.

### 4.5 Dedicated Async Writer & Connection Pool Protection
* When `report_async` is enabled (default: `true`), `ActiveRecordReporter` routes events through an internal `AsyncWriter`:
  * Tasks push normalized report hashes to a thread-safe in-memory queue (`Thread::Queue`).
  * A single background thread pops events and persists them inside an `ActiveRecord::Base.connection_pool.with_connection { ... }` block.
  * This guarantees that reporting will never exhaust the application's database connection pool, regardless of how many tasks or workers run in parallel.
  * On completion or failure, `flush(timeout: 5)` waits for pending events up to the timeout. A full queue drops new events, and persistence failures or timeouts can lose events. A reporter created for a run is closed after flushing; a supplied reporter remains reusable and its owner closes it.

### 4.6 Database Schema Flexibility & Duck Typing
* To prevent tight coupling, `ActiveRecordReporter` does not mandate a rigid schema. It maps reported attributes using reflection:
  * Standard attributes: `execution_id`, `task_name`, `task_type`, `status` (`running`, `success`, `failed`), `started_at`, `finished_at`, `duration_seconds`, `error_message`, `error_backtrace`, and `metrics` (stored in JSON/JSONB or serialized columns).
  * Missing columns on the model are skipped or absorbed into a flexible metadata payload if supported.

---

## 5. Non-Functional Requirements & Operational Considerations

### 5.1 Thread Safety & DB Connection Pool
* Rettle runs pipeline tasks and worker pools concurrently across multiple threads.
* `ActiveRecordReporter` guarantees that database operations are executed strictly within a single dedicated writer thread using `ActiveRecord::Base.connection_pool.with_connection`, preventing connection contention or pool leakage.

### 5.2 Fail-Safe Execution (Non-Blocking Diagnostics)
* Reporting operations must never cause the core ETL pipeline to crash.
* Any exceptions raised within reporter persistence logic (e.g., database timeout or validation failure) must be caught, logged as errors via `Rettle.logger`, and suppressed from aborting the pipeline by default.

### 5.3 Low Overhead & Framework Independence
* Rettle core remains lightweight with zero mandatory runtime dependencies on Rails or ActiveRecord gems.
* In environments without ActiveRecord, `LoggerReporter` operates transparently with zero performance overhead.

---

## 6. Primary User Scenarios

### Scenario 1: Standalone Pipeline with Declarative DSL & Task Worker Pools
```ruby
require 'rettle'

pipeline = Rettle.new
etl = pipeline
# Extract task with automated download provenance
etl.task :extract, 'fetch_orders', to: 'parse_orders' do |task|
  task.download(url: "https://example.com/daily_orders.csv", dir: "/tmp/orders").each do |path|
    task.send({ path: path })
  end
  task.report(source_file: "daily_orders.csv")
end

# Horizontally scaled transform task with 4 concurrent workers
etl.task :transform, 'parse_orders', workers: 4, to: 'load_orders' do |task|
  task.each_recv do |message|
    # Process message
    message[:status] = :validated
    task.send(message)
    task.report(records: (task.metrics[:records] || 0) + 1) # Summed across workers
  end
end

# Load task capturing end-to-end lineage and latency
etl.task :load, 'load_orders' do |task|
  task.each_recv do |message|
    # message.from and message.hops provide full provenance
    save_to_warehouse(message)
    task.report(loaded_records: (task.metrics[:loaded_records] || 0) + 1)
  end
end

pipeline.run
# Automatically emits structured JSON/text lifecycle logs, aggregated worker metrics,
# and task execution summaries via Rettle.logger.
```

### Scenario 2: Rails Batch with ActiveRecord Reporter, Worker Pools & Message Lineage
```ruby
# config/initializers/rettle.rb
Rettle.configure do |config|
  config.report_model = BatchJobExecution
  config.report_async = true
end

# In ActiveJob / Solid Queue job
class DailyOrderSyncJob < ApplicationJob
  def perform
    pipeline = Rettle.new
    etl = pipeline
    etl.task :extract, 'download_catalog', to: 'process_catalog' do |task|
      task.download(url: "https://example.com/catalog.zip", dir: "/tmp/catalog").each do |path|
        task.send(path)
      end
    end

    etl.task :transform, 'process_catalog', workers: :cpu, to: 'persist_catalog' do |task|
      task.each_recv do |message|
        transformed = parse_catalog_row(message)
        task.send(transformed)
        task.report(processed_rows: (task.metrics[:processed_rows] || 0) + 1)
      end
    end

    etl.task :load, 'persist_catalog' do |task|
      task.each_recv do |message|
        save_record(message)
        task.report(
          saved_rows: (task.metrics[:saved_rows] || 0) + 1,
          upstream_source: message.from,
          transit_latency: Time.now - message.timestamp
        )
      end
    end

    pipeline.run(context: { job_id: job_id, queue: queue_name })
  end
end
# Automatically records start, completion, aggregated worker pool metrics (e.g. processed_rows sum),
# download provenance, message latency, and error status to the batch_job_executions table.
```
