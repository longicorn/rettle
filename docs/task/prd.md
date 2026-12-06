# Product Requirements Document (PRD) - Rettle Task Subsystem

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](prd.ja.md)

## 1. Overview & Objectives

### 1.1 Overview
In Rettle, `Rettle::Task` represents the foundational, abstract processing unit of the ETL pipeline. A pipeline is structured as an acyclic graph (DAG) of interconnected tasks that continuously stream data from extraction, through transformation, to final loading.

### 1.2 Purpose & Context
Rettle follows a code-first development approach where core functionality was initially established in code (`lib/rettle/task*.rb`). This document serves to:
* Formalize and document the design, behavior, and interfaces of the Task subsystem in alignment with the declarative DSL (`Rettle.new` and `etl.task`).
* Define `Task` as an abstract unit of execution, decoupling the processing definition and inter-task data flow from pipeline topology wiring and concurrency execution mechanisms.
* Separate topology declaration from task processing; authors manage any access to external state.
* Establish specifications for task worker pools (`workers: N`), transparent message encapsulation (`Rettle::Message`), and ahead-of-time DAG topology resolution.
* Establish reliability and thread-safety requirements for concurrent environments (e.g., multi-threaded background workers such as Solid Queue / ActiveJob).
* Establish design principles and illustrative directions for future concurrency backends beyond the current thread-based execution (e.g., process-based `fork` or Ruby 3 `Ractor`).

### 1.3 Core Concept: Task as an Abstract Processing Unit
A `Task` encapsulates:
* **Role-Specific Processing**: Executing user-provided logic defined for a specific phase (`extract`, `transform`, or `load`).
* **Task Interface**: The block receives `task` for pipeline data flow and configuration; Ruby closures may access external state.
* **Streaming Communication**: Pulling incoming items via `each_recv` (receiving transparent `Rettle::Message` objects) and sending items to destination tasks via `send` (supporting specific routing or broadcasting).
* **Worker Scalability**: Supporting horizontal scaling within a single logical task definition via `workers: N` using competing consumers on shared communication channels.
* **Domain Helpers**: Reusable routines tailored to ETL operations (e.g., streaming download, decompression, character encoding conversion, buffered export).
* **Execution Boundary**: An independent execution context whose execution mechanics (currently `Thread`) can be varied without changing user-facing pipeline definitions.
* **Explicit Data Flow**: Parameters, messages and emitted task results provide explicit interfaces. Authors must avoid unsafe sharing of external mutable state or provide synchronization; Rettle does not enforce isolation.

---

## 2. Architecture & Specifications

### 2.1 Task Types & Definition
Tasks are defined using the declarative DSL method `etl.task(type, name, to: ..., workers: ..., params: ...)` and dynamically composed per instance using Ruby module extension (`extend`) based on their `type`, avoiding class-level monkey patching:
* **`TaskCommon`**: Shared utility methods available to all task types (e.g., `encoding!`).
* **`TaskExtract` (`:extract`)**:
  * Origin of the pipeline. Does not receive incoming data from other tasks.
  * Built-in helpers: `download(url:, dir:, cleanup:)`, `git_clone(url:, dir:)`, automatic archive expansion (`after_download`), and overridable `downloader`.
  * **Thread-Safety & Path Hygiene**: All helper operations avoid altering the process-global working directory (`Dir.chdir`), operating purely via explicit paths (e.g., `File.join(dir, ...)`, `git -C <dir>`).
* **`TaskTransform` (`:transform`)**:
  * Intermediate processing node. Receives data from upstream tasks via `each_recv` and sends transformed data to destination tasks via `send`.
* **`TaskLoad` (`:load`)**:
  * Terminal node of the pipeline. Ingests data and persists it into targets (databases, files, remote storage).
  * Built-in helpers: `export(data:, size:, flush:)` for buffered batching and customizable `exporter(data)`.

### 2.2 Data Flow, Routing & Communication Layer
Task-to-task communication is mediated by the `Rettle::Network` abstraction, providing built-in backpressure:
* **Channel Backing**:
  * **`:queue` (Default)**: Uses Ruby's `SizedQueue` with a bounded buffer (`QUEUE_SIZE = 256` by default, configurable). Pushing to a full queue blocks the sender, naturally preventing unbounded memory growth.
  * **`:pipe`**: Uses Unix `IO.pipe` transmitting serialized objects (length-prefixed hex-encoded `Marshal` payload).
* **Ahead-of-Time DAG Wiring & Topology**:
  * Connections are declared via the `to:` option on `etl.task`.
  * **Auto-Connect**: When `to:` is omitted, tasks are automatically wired sequentially in the exact order of their definition (`task_1 -> task_2 -> ... -> task_n`), regardless of task types.
  * **Fan-In (Multiplexing)**: Multiple upstream tasks specify the same downstream task in their `to:` target. Upstream tasks write into the shared inbound channel of the target task.
  * **Fan-Out (Targeted Routing & Broadcasting)**: A task specifies an array of targets `to: ['target_a', 'target_b']`. Inside the task block, items can be routed conditionally via `task.send(data, to: 'target_a')` or broadcast to all downstream targets via `task.send(data)`.
  * Outer `etl.connect` wiring blocks are eliminated; DAG resolution and channel setup occur ahead of time before task execution begins.
* **Transparent Message Wrapping (`Rettle::Message`)**:
  * Sender tasks pass raw application payloads to `task.send(data)`.
  * The network communication layer automatically wraps items into a `Rettle::Message` object (via delegator such as `SimpleDelegator`).
  * Downstream receivers consuming items in `task.each_recv do |data|` can access payload methods transparently (e.g., `data[:key]`, `data.id`), while also accessing pipeline metadata such as `data.from` (the name of the sending task) and `data.raw`.
  * *(Detailed architectural specifications and requirements are consolidated in [Message Subsystem PRD](../message/prd.md) and [Message Subsystem ADR](../message/adr.md))*
* **Task Worker Pools & Competing Consumers**:
  * Tasks support `workers: N` (or `workers: :cpu`) to instantiate multiple concurrent worker threads running the same task block.
  * Upstream senders push items to downstream task channels without knowing downstream worker counts.
  * Downstream workers concurrently pull items from the shared channel using competing consumers (work-stealing), automatically balancing the workload.
  * Supports arbitrary worker topologies: `1:N` distribution, `N:M` processing, and `N:1` aggregation.
  * End-of-stream (EOF / `nil`) propagation is synchronized across worker pools: a downstream channel receives an EOF signal only when all upstream workers connected to that channel have completed successfully. If any upstream worker fails or aborts, EOF is withheld and downstream tasks are prevented from treating partial streams as complete.

### 2.3 Execution, Supervision & Error Propagation
* **Concurrency Mechanism**: Each task worker runs in an independent Ruby `Thread` (or execution context) managed by the task supervisor.
* **Lifecycle Delegation**: `Task` manages worker thread lifecycles (`run`, `join`, `kill`).
* **Supervision & Fail-Fast Propagation**: The supervisor monitors worker events (and supports IPC watchdog notification for multi-process environments). If any worker encounters an unhandled exception:
  1. The worker reports the failure event to the supervisor and retains the exception.
  2. The supervisor cancels active channels and halts all other tasks and workers in the pipeline immediately, ensuring downstream workers do not proceed to post-stream logic or consume partial streams as normal EOF.
  3. The supervisor re-raises the original exception to the caller (`Rettle#run` / `run!`).
  4. The library never calls `exit`, allowing enclosing job runners (ActiveJob, Rake, test suites) to retry, log, or alert normally.

### Task results

`etl.task` returns a `Rettle::TaskResult`. Each `task.emit(data)` copies its value using Marshal and appends it to the logical task's results, shared by its workers. After the whole pipeline succeeds, `values` returns a copy of the result array. Empty results and nil values are retained; emission order across workers is unspecified. Before or during a run and after failure, `values` raises; a new run invalidates the previous values. The block's return value is ignored. Results are held in memory, and process workers remain future work.

### 2.4 Task Parameters and Results
To make data flow explicit and reduce reliance on shared closures:
* **Explicit Parameter Injection**: Tasks accept initial parameters explicitly via `etl.task(name, params: { ... })`, accessible within the task execution block via `task.params`, eliminating dependency on captured external variables.

---

## 3. Concurrency & Execution Extensibility (Future Directions)

### 3.1 Decoupling Concurrency from Processing Logic
While `Rettle::Task` currently executes on Ruby `Thread`s, `Task` itself is designed as an abstract unit of work. The specific concurrency engine should eventually be treatable as a pluggable backend or execution strategy, allowing Rettle to adapt to diverse workloads without modifying task logic.

### 3.2 Illustrative Concurrency Models

```mermaid
flowchart TD
    TaskDef["Task Definition (Abstract Processing Unit)"] --> Runner{"Execution Backend"}
    Runner -->|Current Default| ThreadBackend["Thread Runner<br/>(In-Memory / GVL Bound)"]
    Runner -->|Illustrative Example| ForkBackend["Fork Runner<br/>(Multi-Process / IPC / GVL Bypass)"]
    Runner -->|Illustrative Example| RactorBackend["Ractor Runner<br/>(Actor Model / Shareable Objects)"]
```

* **Thread Runner (Current Baseline)**:
  * *Characteristics*: Lightweight, shared in-memory object reference, minimal overhead.
  * *Trade-offs*: Constrained by Ruby's Global VM Lock (GVL) during CPU-intensive data transformations. Ideal for I/O-bound tasks.
* **Fork / Multi-Process Runner (Illustrative Example)**:
  * *Characteristics*: Spawns isolated OS processes for tasks using `fork`.
  * *Opportunities*: Completely bypasses the GVL, utilizing multi-core CPUs for heavy parsing and transformation.
  * *Considerations*: Requires IPC data transfer (aligning naturally with `Network`'s `:pipe` mode) and explicit handling of file descriptors and database connections across process boundaries.
* **Ractor Runner (Illustrative Example)**:
  * *Characteristics*: Employs Ruby 3's native actor-model concurrency (`Ractor`).
  * *Opportunities*: Multi-core parallel execution within a single OS process without process-forking overhead.
  * *Considerations*: Adheres to strict object sharing rules (deeply frozen or moved objects) and Ractor communication ports.

### 3.3 Extensibility Principles
* **DSL Stability**: The user-facing API (`etl.task`, `task.each_recv`, `task.send`) must remain consistent regardless of the underlying concurrency runner.
* **Separation of Concerns**: Task domain logic (ETL operations and helpers) must not leak assumptions about specific concurrency primitives.

---

## 4. Functional Requirements

### 4.1 Task Definition & Configuration
* **FR-1**: Must allow defining tasks using `etl.task(type, name, to: ..., workers: ..., params: ...)` with explicit types (`:extract`, `:transform`, `:load`) and unique task names.
* **FR-2**: Must inject appropriate module helpers (`TaskCommon`, `TaskExtract`, `TaskTransform`, `TaskLoad`) per task instance via `extend` based on the task type.
* **FR-3**: Must execute custom logic with a `task` block parameter (`do |task| ... end`). Authors should avoid outer `etl` references; Ruby does not prevent them.

### 4.1.1 Lifecycle Callbacks and Errors

A compiled pipeline accepts `on_start`, `on_finish`, and `on_error` blocks. Each callback receives a hash containing `scope` (`:pipeline` or `:task`) and `execution_id`. Task events include `name` and `type`; finish events include `status`, and task finish events include aggregated `metrics`. Error events include `error`. A task event refers to the logical task pool, not an individual worker. `on_error` precedes `on_finish` for a failed scope.

Callbacks are serialized within a run; they may execute on the pipeline or worker thread. `StandardError` from a callback is logged and suppressed. Callbacks registered during a run take effect on the next run. Task authors remain responsible for external state accessed by callbacks.

Framework runtime errors include `Rettle::Error`, `Rettle::UndefinedError`, and network errors derived from `Rettle::Error`. `Rettle::TaskExtract::UndefinedError` remains an alias of `Rettle::UndefinedError`. DSL validation errors retain their `ArgumentError` ancestry for compatibility.

### 4.2 Stream Processing & Channel Management
* **FR-4**: `Task#each_recv` must iterate over incoming data items wrapped transparently in `Rettle::Message`, allowing direct payload access while exposing `.from` and metadata, continuing until an end-of-stream indicator (`nil`) is encountered.
* **FR-5**: `Task#send` must support sending data to downstream channels:
  * When a single downstream task exists, `task.send(data)` writes to that channel.
  * When multiple downstream targets exist (fan-out), `task.send(data, to: 'target')` routes to the specified target, and `task.send(data)` broadcasts to all downstream channels.
  * Extract tasks have no inbound channel.
* **FR-6**: Ahead-of-time DAG channel resolution must automatically create and manage communication channels. Upon successful completion of upstream tasks, downstream channels must be closed cleanly to deliver EOF. Upon upstream failure, channels must be cancelled or aborted rather than delivering normal EOF, ensuring downstream consumers do not misinterpret stream truncation as successful completion.

### 4.3 Task Helpers
* **FR-7 (Extract - Downloader Robustness & Streaming)**:
  * Must support URL downloading with optional automatic cleanup and target directory preparation.
  * Must write response bodies via direct disk streaming (`Net::HTTP` chunked streaming) to avoid loading large payloads into memory.
  * Must support following HTTP redirects (301/302) with a configurable maximum redirect limit.
  * Must support network timeouts (open/read) and transient error retries.
  * Must support retrieving download metadata (`etag`, `last_modified`, `content_length`, `sha256`) and conditional HTTP requests (`If-None-Match`, `If-Modified-Since`) to detect unchanged resources (HTTP 304) and skip redundant downloads/tasks.
* **FR-8 (Extract - Git Repository Sync)**:
  * Must support Git repository cloning and pull synchronization using directory-targeted commands (`git -C <dir>`), preserving dots in repository names without altering `Dir.pwd`.
* **FR-9 (Extract - Archive Decompression)**:
  * Must automatically decompress downloaded archives (ZIP, `.tar.gz`, `.gz`) into the target directory, handling stored entries and colons in filenames without mutating `Dir.pwd`.
* **FR-10 (Common - File Encoding)**:
  * Must support file encoding conversion to the requested encoding (UTF-8 by default) via temporary file swapping; callers can specify the source encoding (default: Ruby external encoding).
* **FR-11 (Load - Buffered Export)**:
  * Must provide an in-memory buffer (`export`) that automatically triggers batch flushing (`exporter`) when the buffer threshold is reached or when explicitly flushed; `false` is a valid item and `nil` means no item.

### 4.4 Supervision & Lifecycle
* **FR-12**: Must support concurrent task and worker startup (`run`), synchronous waiting (`join`), and termination (`kill`).
* **FR-13 (Error Handling & Propagation)**: Must alert the supervisor immediately upon unhandled exceptions within any task execution thread/worker, cancel active channels, cleanly terminate peer tasks before they can execute post-stream processing on partial inputs, and re-raise the initial exception to the caller without invoking `Kernel.exit`.
* **FR-14 (Observability & Lifecycle Hooks)**: Must provide hooks for pipeline and task events (`on_start`, `on_finish`, `on_error`) and support item processed counters.
* **FR-15 (Configuration & Error Hierarchy)**: Must allow configuring logger instances (e.g., `Rails.logger`), queue buffer size (`queue_size`), and provide standardized exceptions under `Rettle::Error` (e.g., `Rettle::UndefinedError`).

### 4.5 Task Parameters & Result Collection
* **FR-16 (Explicit Parameter Injection)**: `etl.task` must accept initial parameters (`params: ...`) and make them accessible inside the task block via `task.params`, removing the need to capture mutable external closures.
* **FR-17 (Task results)**: Each task result handle exposes values emitted by all workers of that task.
* **FR-18 (Explicit Communication)**: Provide streaming channels for task data exchange; authors manage shared state safely.

### 4.6 Concurrency Scaling & Declarative Topology
* **FR-19 (Task Worker Pools)**: Must support `workers: N` (or `workers: :cpu`) on task definitions, spawning N concurrent worker threads that consume from the task's shared inbound channel (competing consumers). Must coordinate EOF signals across worker topologies (`1:N`, `N:M`, `N:1`), ensuring downstream channels close with EOF only after all contributing workers complete successfully. If any contributing worker fails, EOF must not be delivered.
* **FR-20 (Declarative Topology & Auto-Connect)**:
  * Must support declaring downstream connections via `to:` (single target or array of targets).
  * When `to:` is omitted, must automatically connect tasks in the exact sequential order they are defined (`task_1 -> task_2 -> ... -> task_n`), regardless of task types.

---

## 5. Non-Functional Requirements

### 5.1 Performance & Memory Footprint
* **Backpressure**: Memory consumption must remain bounded during high-volume streaming by leveraging bounded communication channels (`SizedQueue` or OS pipes).
* **Streaming I/O**: Large file downloads and exports must operate in streaming mode to keep task memory footprint minimal and independent of payload size.
* **Low Latency Hand-off**: Data passing between tasks must minimize serialization overhead when running in shared-memory environments.
* **Work-Stealing Efficiency**: Competing consumer worker pools must achieve high throughput without lock contention or idle workers when data is available.

### 5.2 Reliability & Fault Tolerance
* **Process-Global State Hygiene (Thread-Safety)**: Task helpers must never call `Dir.chdir` or mutate global process state. All path operations must be explicit and safe for concurrent execution in multi-threaded environments (e.g., Solid Queue workers).
* **External State and Execution Backends**: Ruby code may access shared state. Authors must assess synchronization and backend-specific behavior; identical behavior across backends is not guaranteed.
* **Library Discipline**: Rettle must behave strictly as an embeddable library. Failures must propagate as standard Ruby exceptions rather than halting the Ruby VM via `exit`.
* **Fail-Fast Termination**: The failure of an individual task or worker must not leave the pipeline in a hung or zombie state; the supervisor monitoring mechanism must guarantee cancellation of peer channels, termination of peer task threads, and propagation of the task exception to the caller.
* **External Side-Effects and Consistency**: Side-effects already committed by tasks prior to failure cannot be rolled back by the framework. Fail-fast termination guarantees that downstream tasks do not execute subsequent batch cleanup or post-stream actions on truncated streams.
* **Idempotent Resource Cleanup**: Network channels and intermediate files (such as download working directories) must support safe, idempotent cleanup.

### 5.3 Maintainability & Compatibility
* **Ruby Compatibility**: Compatible with modern Ruby versions (Ruby 3.0+).
* **Modular Extensibility**: Helpers and future concurrency runners must be modularly structured to allow isolated testing and independent evolution.
