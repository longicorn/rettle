# Architecture Decision Records (ADR) - Rettle

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](adr.ja.md)

This document records the architectural and design decisions established for the Rettle ETL framework.

---

## ADR-001: Pipeline Architecture & Concurrent Task Execution

### Status
Accepted

### Context
Data ingestion and ETL workflows naturally divide into distinct phases: data retrieval (Extract), data normalization/enrichment (Transform), and persistence (Load). Monolithic or sequential ETL scripts suffer from tight coupling, high execution latency on I/O-bound operations (such as HTTP downloads or database queries), and difficulties in managing error boundaries between stages.

### Decision
* Adopt a **Pipeline Architecture** where ETL workflows are decomposed into discrete, single-responsibility tasks (`Extractor`, `Transformer`, `Loader`).
* Execute each task concurrently within its own execution context—using Ruby threads (`Thread`). Process and Ractor workers are outside the current scope and require separate design.
* Encapsulate low-level concurrent synchronization (channel initialization, thread joining, termination detection, and socket/pipe cleanup) inside the `Rettle` engine so users only need to define pipeline tasks and their linkages via an intuitive DSL.

### Consequences
* **Positive**: High throughput for I/O-bound workflows; clear separation of concerns; highly readable and testable ETL logic.
* **Negative**: Introduces concurrency complexities under the hood (e.g., race conditions, deadlocks, stream closure handling), which the framework must robustly isolate and manage internally.

---

## ADR-002: Streaming Inter-Task Communication and Backpressure

### Status
Accepted

### Context
Processing large datasets (ranging from hundreds of megabytes to tens of gigabytes) often leads to out-of-memory (OOM) errors if all data is read and held in memory simultaneously. In an unconstrained producer-consumer model, an extractor can easily overwhelm a slower downstream transformer or database loader.

### Decision
* Implement inter-task communication via `Rettle::Network`, leveraging Ruby's native streaming primitives: `IO.pipe` (UNIX pipe semantics) and bounded queues (`SizedQueue` with a default `QUEUE_SIZE = 256`).
* Rely on native OS/runtime blocking: when downstream buffers fill up, the upstream producer's write call blocks until capacity becomes available (automatic backpressure).

### Consequences
* **Positive**: Consistent, minimal memory footprint regardless of total dataset size; robust protection against OOM; natural streaming behavior.
* **Negative**: Requires careful handling of EOF (End-of-File) signals and graceful pipe closure to prevent deadlocks when an error terminates a task prematurely.

---

## ADR-003: Single Input Principle (Disallowing Fan-In / Merging)

### Status
Superseded by ADR-005

### Context
In data pipeline design, directed acyclic graphs (DAGs) can theoretically support both branching (one-to-many fan-out) and merging (many-to-one fan-in). However, supporting multi-input merges introduces severe complexity in termination synchronization (knowing when *all* upstream producers have completed), deadlock resolution, and buffering multiple upstream channels.

### Decision
* Enforce the **Single Input Principle**: each task (especially `Loader`) accepts data from exactly one upstream task.
* **Supported Flow Patterns**:
  * Linear: `Extractor -> Transformer -> Loader` (or `Extractor -> Loader`)
  * Chaining: `Extractor -> Transformer 1 -> Transformer 2 -> Loader`
  * Fan-Out / Branching: `Extractor -> Transformer 1` and `Extractor -> Transformer 2`
* **Prohibited Flow Patterns**:
  * Fan-In / Merging: `(Transformer 1, Transformer 2) -> Loader` is explicitly disallowed.
* If multiple branches need to be loaded, each branch must connect to its own dedicated `Loader`.

### Consequences
* **Positive**: Pipeline lifecycle, termination detection, and resource cleanup remain predictable, robust, and mathematically simple.
* **Negative**: Workflows requiring join/merge operations across parallel streams must perform the merge inside a single transformer or coordinate across distinct pipelines.

---

## ADR-004: Ruby Native Stack, Testing Policy, and Engineering Conventions

### Status
Accepted

### Context
To maintain Rettle as a lightweight, embeddable personal framework suitable for Ruby on Rails integration, external dependencies must be minimized. Consistent coding style, rigorous typing support, and comprehensive test coverage are essential for maintainability.

### Decision
1. **Technology Stack**:
   * Target Ruby 3.x using the Ruby Standard Library (`csv`, `io/wait`, `socket`, `etc`).
   * Avoid heavyweight external dependencies in core runtime.
2. **Testing Standards**:
   * Utilize `Minitest` as the primary testing framework.
   * Adhere to a **Test-First Policy**: write failing tests verifying behavior before implementing new features or bug fixes.
   * Test files reside under `test/` following the `test_{src_file}.rb` naming convention.
3. **Code Style & Documentation**:
   * Use `# frozen_string_literal: true` at the top of all Ruby source files.
   * Maintain 2-space indentation and standard Ruby naming conventions (`snake_case` for methods/variables, `PascalCase` for classes/modules).
   * Document public APIs using YARD annotations.
   * Provide RBS type signatures under `sig/` (e.g., `sig/rettle.rbs`) to support static type checking.

### Consequences
* **Positive**: Zero dependency bloat; frictionless integration into Rails applications; high long-term code quality and stability.
* **Negative**: Core helper functionalities (such as decompression or HTTP fetching) must be implemented using standard libraries or carefully selected lightweight components.

---

## ADR-005: Ahead-of-Time DAG Topology & Multiplexing (Fan-In and Fan-Out Routing)

### Status
Accepted (Supersedes ADR-003)

### Context
ETL pipelines often require combining multiple data streams (fan-in / multiplexing) into a single downstream transformation or loading step, as well as branching a single stream into multiple downstream targets (fan-out / routing). Previously, ADR-003 disallowed fan-in due to synchronization and termination complexities. As pipeline requirements evolved, declarative topology declaration and flexible routing became essential.

### Decision
* **Ahead-of-Time DAG Resolution**:
  * Define downstream topology declaratively on task declarations using `to:` (e.g., `etl.task :extract, 'task0', to: 'task1'`).
  * If `to:` is omitted, automatically connect tasks sequentially in the order they are defined (`task_1 -> task_2 -> ... -> task_n`), regardless of task types.
* **Fan-In (Multiplexing)**:
  * Allow multiple upstream tasks to specify the same downstream target task in `to:`.
  * The downstream task consumes items from a unified input channel, completing only when all upstream producers have terminated and their channels are exhausted.
* **Fan-Out (Branching & Routing)**:
  * Specify an array of targets in `to: [...]` (e.g., `to: ['target_a', 'target_b']`).
  * Support targeted routing via `task.send(data, to: 'target_a')` and broadcasting to all registered downstream targets via `task.send(data)`.

### Consequences
* **Positive**: Greatly expands pipeline expressiveness, supporting complex DAG workflows with minimal boilerplate. Auto-connect maintains succinct syntax for linear pipelines.
* **Negative**: The runtime must manage coordinated EOF signaling and termination synchronization across multiple upstream pipes or queues to prevent deadlocks or premature completion.

---

## ADR-006: Declarative DSL, Task Isolation, and Transparent Message Wrapping

### Status
Accepted

> [!NOTE]
> Detailed architectural decisions for the declarative DSL, auto-connect semantics, task isolation, and static DAG validation are consolidated in [DSL Subsystem ADR (`docs/dsl/adr.md`)](dsl/adr.md).
> Detailed architectural decisions for message encapsulation, multi-hop lineage, and collision resolution are consolidated in [Message Subsystem ADR (`docs/message/adr.md`)](message/adr.md).

### Context
In earlier designs, task execution logic was coupled with pipeline wiring. Tasks accessed outer `etl` instances or called inline connection methods, leading to fragile scoping, difficult testing, and maintenance hurdles. Additionally, tasks had no uniform way to determine the provenance (source task) of incoming data items without manual or invasive payload wrapping.

### Decision
1. **Declarative Pipeline DSL**:
   * Use `Rettle.new` and `etl.task` for pipeline definitions.
   * Standardize task definitions using `etl.task(...)`.
2. **Task Execution and Author Responsibility**:
   * Task execution blocks receive `task` for data flow and configuration (e.g., `task.send(data)`, `task.each_recv do |data|`). Ruby does not enforce isolation from outer state; authors must avoid unsafe shared state and synchronize any intentional sharing.
   * Declare topology outside execution blocks; authors should avoid references to outer `etl` instances and inline connection wiring.
3. **Transparent Message Wrapping (`Rettle::Message`)**:
   * Tasks send raw data items via `task.send(data)`.
   * The network layer encapsulates each item in a `Rettle::Message` object implemented via delegation (`SimpleDelegator`).
   * Receiving tasks interact with payloads naturally (e.g., `data[:key]`, `data.some_method`), while accessing metadata such as `data.from` (the originating task name) and `data.raw`.

### Consequences
* **Positive**: Clean separation of pipeline configuration and execution logic; tasks are modular and easily unit-testable in isolation; seamless source tracking across pipeline stages without breaking existing data payload access patterns.
* **Negative**: Slight overhead from delegator object allocation; developers must be aware of method collisions between message metadata methods (`.from`, `.raw`) and underlying payload methods if present.

---

## ADR-007: Task Worker Pools & Automatic Load Balancing (Competing Consumers)

### Status
Accepted

### Context
In data-intensive pipelines, execution bottlenecks frequently arise in specific CPU-bound transformations or I/O-bound stage reads (e.g. decompressing hundreds of directories, parsing thousands of CSV files). Requiring users to manually duplicate task declarations (e.g., `parse_1`, `parse_2`, ..., `parse_10`) and manually implement partition/routing logic (e.g., `task.send(data, to: :random)`) creates severe DSL noise, tight coupling, and suboptimal resource utilization when processing speeds across items vary.

### Decision
* **Task Worker Pools via `workers:`**:
  * Allow tasks to specify worker concurrency on their definition: `etl.task :transform, 'parse_data', workers: 10 do |task| ... end` (default is `workers: 1`, with support for `workers: :cpu` using available CPU cores).
  * The engine instantiates N concurrent worker threads (or processes) executing the exact same task block.
* **Competing Consumers Architecture (Automatic Load Balancing & Aggregation)**:
  * Each task possesses a shared, synchronized input communication channel (`SizedQueue` or multiplexed pipe).
  * **1:N Distribution (Dispatching)**: When a single upstream task sends data via `task.send(item)`, it deposits into the downstream task's input channel. The N downstream workers pull items on demand (work-stealing), naturally balancing the workload regardless of variances in individual item processing time.
  * **N:M Processing**: N upstream workers write concurrently to the downstream task's input channel; M downstream workers consume from it.
  * **N:1 Aggregation**: N upstream workers send data to a single downstream loader (`workers: 1`). All items are seamlessly aggregated into the single loader channel.
* **Transparent Routing**:
  * Senders remain completely oblivious to downstream worker counts, calling simply `task.send(data)`.
  * Receivers iterate over `task.each_recv do |data|` without awareness of upstream worker counts.
* **Worker EOF Synchronization**:
  * For a task with N upstream workers, the engine transmits an EOF signal downstream only after all N workers have finished execution.
  * When downstream workers receive EOF and exhaust buffered items, all M workers exit their receive loops and terminate gracefully.

### Consequences
* **Positive**: Trivial horizontal scaling for bottleneck stages without modifying task logic; optimal dynamic load balancing without manual partitioning code; seamless integration with DAG topology for 1:N, N:M, and N:1 patterns.
* **Negative**: Record ordering is nondeterministic across concurrent workers.
