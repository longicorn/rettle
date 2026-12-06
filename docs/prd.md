# Product Requirements Document (PRD) - Rettle

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](prd.ja.md)

## 1. Product Overview & Background

### 1.1. Overview
Rettle is a lightweight, personal ETL (Extract, Transform, Load) framework designed specifically for Ruby and Ruby on Rails environments. It emphasizes simplicity and speed, solving common concurrency and complexity bottlenecks found in traditional ETL tooling while offering an intuitive, native Ruby developer experience.

### 1.2. Background & Problem Statement
Individual developers and small engineering teams face significant friction when implementing data pipelines with existing tools:
* **Excessive Complexity & High Learning Curve**: Many enterprise ETL frameworks (e.g., Apache Airflow, Embulk) are feature-heavy, require complex configuration, and introduce overhead disproportionate to personal or small-to-medium project needs.
* **Concurrency & Parallel Processing Hurdles**: Implementing stable multi-threaded or multi-process execution across pipeline steps (Extract, Transform, Load) is error-prone and complex to configure manually.
* **Coupled Execution & Topology Logic**: Tight coupling between pipeline topology definitions and task execution blocks complicates maintenance, testability, and flexible routing (fan-in/fan-out).
* **Developer Experience in Ruby**: Viable options within the Ruby ecosystem are limited (e.g., Kiba is no longer actively maintained). Adopting Python-based or external tooling introduces language fragmentation and impedance mismatch with Ruby applications.
* **Auditability & Traceability**: Demonstrating when, where, and how data was extracted, transformed, and loaded often requires developers to implement custom logging and source-tracking mechanisms from scratch.

### 1.3. Solution Vision
Rettle addresses these challenges by providing:
* **Declarative Ruby DSL & Task Isolation**: An idiomatic pipeline definition via `Rettle.new` and `etl.task` that decouples topology from execution logic. Task blocks receive `task` for data flow and configuration; Ruby closures can access outer state, so authors must manage shared state safely.
* **Ahead-of-Time DAG Topology & Flexible Routing**: Declarative topology via `to:` options on task definitions supporting fan-in and fan-out, as well as automatic sequential wiring based on definition order when `to:` is omitted.
* **Task Worker Pools & Automatic Load Balancing**: Horizontal scaling of individual tasks via `workers: N` (or `workers: :cpu`). The runtime handles automatic work-stealing distribution (`1:N`, `N:M`) and aggregation (`N:1`) over shared task channels without sender-side routing complexity.
* **Transparent Message Wrapping**: Seamless message encapsulation that exposes pipeline metadata (such as source task identity via `.from`) while delegating payload operations transparently to the underlying data object.
* **Built-in Concurrency**: Thread-based concurrent execution of pipeline stages for I/O-bound workloads. Process and Ractor workers require future design.
* **Built-in Routine Helpers**: Standardized helpers for recurring tasks, such as remote file downloading, decompression (e.g., ZIP), encoding normalization, and bulk database inserts.
* **Auditable Logging**: Native logging and execution tracking to verify data integrity and execution provenance.

---

## 2. Target Users & Scope

### 2.1. Target Users
* **Primary**: Individual developers building Ruby on Rails applications who need to implement reliable, high-speed data ingestion pipelines without managing complex external orchestrators.
* **Secondary**: Ruby developers seeking a lightweight, embeddable ETL framework with minimal external dependencies.

### 2.2. In Scope
* Declarative pipeline definition via `Rettle.new` and `etl.task(...)`.
* Decoupled task execution using explicit block parameters (`task.send`, `task.each_recv`).
* Ahead-of-time DAG topology resolution supporting linear chains, fan-in (multiplexing), and fan-out (targeted routing and broadcasting).
* Task worker pools (`workers: N`, `workers: :cpu`) with automatic load balancing and aggregation across arbitrary worker topologies (`1:N`, `N:M`, `N:1`).
* Transparent message wrapping preserving payload access while exposing metadata (e.g., `.from`, `.raw`).
* Ingestion and transformation of file-based data sources (e.g., CSV, TSV, JSON) into relational databases.
* Thread-based pipeline execution with backpressure over pipes (`IO.pipe`) or bounded queues (`SizedQueue`); the transport does not select the worker execution model.
* Reusable helper modules for downloading, file extraction, encoding conversion, and database loading.

### 2.3. Out of Scope
* Large-scale distributed workflow orchestration (e.g., distributed cluster scheduling comparable to Apache Airflow).
* Graphical User Interfaces (GUI) for pipeline authoring and monitoring.
* Continuous real-time stream processing engines (e.g., Apache Kafka / Apache Flink equivalents).

---

## 3. Core Solutions & Feature Map

| Core Problem | Solution Feature | Priority |
| :--- | :--- | :--- |
| Coupled pipeline wiring and task logic | Declarative DSL (`Rettle.new`, `to:` syntax, auto-connect) and task execution blocks decoupled from topology | High |
| Complex routing & multi-source/destination pipelines | Ahead-of-time DAG resolution supporting fan-in and fan-out routing (`task.send(data, to: ...)` / broadcast) | High |
| Single-worker bottlenecks in CPU/IO intensive tasks | Task worker pools (`workers:`) with automatic competing-consumer dispatch and aggregation (`1:N`, `N:M`, `N:1`) | High |
| Source tracking & metadata loss between stages | Transparent message encapsulation (`Rettle::Message`) exposing `.from` and metadata via delegation | High |
| Large data processing under memory constraints | Streaming data processing with backpressure via pipes and bounded queues | High |
| Manual concurrency configuration | Thread-based task execution engine | High |
| Repetitive boilerplate code | Built-in helpers for download, archive extraction, encoding conversion, and batch export | Medium |
| Lack of pipeline auditability | Standardized logging covering execution states, throughput, and error reporting | Medium |

---

## 4. Primary User Scenarios

### Scenario 1: Linear Pipeline with Auto-Connect
1. The developer defines a pipeline using `Rettle.new`.
2. Tasks are defined in sequential order (`extract`, `transform`, `load`) without explicit `to:` targets; Rettle automatically connects them in definition order.
3. The `extract` task streams records via `task.send(record)`.
4. The `transform` task receives items via `task.each_recv { |row| ... }` without any dependency on outer ETL state, transforms attributes, and forwards them via `task.send(row)`.
5. The `load` task performs bulk inserts into the destination database.
6. Task workers run concurrently in threads with backpressure.

### Scenario 2: Fan-in Multiplexing and Fan-out Routing with Message Metadata
1. The developer declares two upstream extract tasks (`extract_a`, `extract_b`), both pointing downstream to a unified transform task via `to: 'normalize'` (fan-in).
2. The `normalize` task consumes data from both sources and checks `data.from` to identify the origin task and apply source-specific mappings, while calling payload methods directly (e.g., `data[:field]`).
3. The `normalize` task declares downstream targets `to: ['db_load', 'audit_log']` (fan-out).
4. For critical events, `normalize` broadcasts to all downstream tasks via `task.send(data)`; for regular records, it routes specifically via `task.send(data, to: 'db_load')`.
5. All connections and channels are resolved ahead of time during pipeline construction.

### Scenario 3: Task Worker Pools with 1:N Distribution, N:M Processing, and N:1 Aggregation
1. The developer defines a single download extractor (`workers: 1` by default), streaming extracted file/directory paths downstream via `task.send(dir_path)`.
2. `read_data` declares `workers: 10`, automatically spawning 10 concurrent worker threads that pull incoming paths from the shared channel (competing consumers / work-stealing) without the sender knowing the downstream worker count.
3. Each `read_data` worker reads CSV records and streams rows to `parse_data` (`workers: 10`), seamlessly load-balancing records across 10 parse workers (N:M).
4. `parse_data` streams processed rows to `load_db` (`workers: 1`), where all rows from the 10 parse workers are automatically aggregated into a single loading channel (N:1) for bulk database persistence.
5. All worker termination and EOF synchronization are managed transparently by the engine.

---

## 5. Domain Model & Ubiquitous Language

| Concept | Code Name | Description |
| :--- | :--- | :--- |
| **Pipeline Definition DSL** | `Rettle.new` | Creates an instance for defining tasks and topology. |
| **Framework Engine** | `Rettle` | The core engine that orchestrates DAG topology resolution, task registration, channel wiring, and execution. |
| **Task** | `Rettle::Task` | Fundamental execution unit representing an ETL phase, receiving a `task` block parameter for data flow and configuration. |
| **Task Worker Pool** | `workers:` option | Horizontal scaling per task; spawns N worker instances sharing an input channel with automatic load balancing (`1:N`, `N:M`) and aggregation (`N:1`). |
| **Extractor Task** | `Rettle::TaskExtract` / `:extract` | Task responsible for fetching and extracting data from external sources. |
| **Transformer Task** | `Rettle::TaskTransform` / `:transform` | Task responsible for receiving upstream data, applying business rules, and passing results downstream. |
| **Loader Task** | `Rettle::TaskLoad` / `:load` | Task responsible for writing transformed records into the target storage or database. |
| **Message Wrapper** | `Rettle::Message` | Transparent delegator wrapping data items transferred between tasks, exposing metadata (e.g., `.from`, `.raw`). |
| **Network Channel** | `Rettle::Network` | Communication channel between tasks, using `IO.pipe` or `SizedQueue`. |
| **Pipeline / DAG** | *(Conceptual)* | The directed acyclic graph established by `to:` declarations or automatic sequential connection. |
