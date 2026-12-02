# Architecture Decision Record (ADR) - Rettle Task Subsystem

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](adr.ja.md)

* **Status**: Accepted
* **Date**: 2026-11-21 (Updated: 2026-11-30)
* **Deciders**: Rettle Core Contributors
* **Consulted**: `docs/task/prd.md`, `docs/adr.md`, `lib/rettle/task*.rb`, `lib/rettle/network.rb`

---

## 1. Context & Problem Statement

Rettle is a code-first ETL framework in Ruby. An ETL pipeline consists of discrete data ingestion, transformation, and export steps arranged as a directed acyclic graph.

In defining and refining the `Rettle::Task` subsystem, we must address key architectural requirements:
1. **Concurrency and Extensibility**: How can task execution remain decoupled from the underlying concurrency mechanism (threads, processes, or actors) while preserving a clean, uniform DSL for pipeline developers?
2. **Backpressure and Streaming Communication**: How should tasks transfer streaming data records without risking unbounded memory growth or complex synchronization protocols?
3. **Supervision and Library-Friendly Error Semantics**: How should failures in concurrently running tasks be detected and propagated to enclosing application frameworks (e.g., ActiveJob, Solid Queue, Rake) without process abortion?
4. **Thread Safety and Process-Global State Hygiene**: How can task helpers perform file, network, and archive operations concurrently without mutating process-wide state (such as `Dir.pwd`)?
5. **Streaming Downloader and Cache Strategy**: How should large data sources be fetched reliably without unbounded memory usage or redundant network transfers?
6. **Task Isolation & Pipeline Topology**: How can task execution logic be isolated from pipeline topology and connection wiring without outer pipeline references or fragile closures?
7. **Item Provenance & Message Semantics**: How can receiving tasks identify the originating source of an item under multiplexed fan-in or branching topologies without intrusive manual wrapping in user logic?
8. **Intra-Task Scalability & Bottleneck Handling**: How can computationally intensive or slow stages scale horizontally within the pipeline without manual task duplication or complex partitioning logic?

---

## 2. Decision Summary

| Decision Area | Chosen Approach | Primary Rationale |
| :--- | :--- | :--- |
| **Execution Model** | Abstract Processing Unit with Pluggable Backend (Current: `Thread`) | Decouples task logic from concurrency; leaves future `fork` and `Ractor` execution for separate design, including its interaction with Network. |
| **Data Flow & Backpressure** | Bounded Channel via `Rettle::Network` (`SizedQueue` / `IO.pipe`) | Enforces backpressure naturally by blocking upstream senders; prevents out-of-memory errors on high-throughput streams. |
| **Pipeline Supervision & Errors** | Fail-Fast Supervision with Channel Cancellation & Re-raised Exceptions | Immediate cancellation of active channels and abort of peer tasks upon failure, followed by propagation of the original exception to caller without invoking `Kernel.exit`. |
| **Thread Safety & State Hygiene** | Complete Elimination of `Dir.chdir` and Class Mutation | Avoids process-global race conditions in multi-threaded workers (Solid Queue); attaches helpers via instance `extend`. |
| **Downloader & Ingestion** | Chunked Disk Streaming with Redirects, Retries & Conditional Cache | Prevents OOM crashes on multi-gigabyte downloads; handles network flakiness; skips redundant processing via 304 Not Modified. |
| **Parameters & Result Collection** | Explicit Parameter Injection & Per-Task Emission | Provides explicit data flow; authors remain responsible for shared state and backend-specific behavior. |
| **Task Isolation & Topology** | Task Parameter (`task`) & Declarative `to:` Option | Enables explicit data flow and topology; authors avoid outer dependencies. |
| **Message Encapsulation** | Transparent `Rettle::Message` via Delegator Pattern | Provides seamless access to payload methods while transparently exposing metadata (`.from`, `.raw`) without breaking consumer contracts. |
| **Task Worker Pools & Concurrency** | Competing Consumers (`workers: N`) on Shared Channels | Enables trivial horizontal scaling for bottleneck tasks; automatically balances workloads across workers (work-stealing) with coordinated EOF termination upon successful completion. |

---

## 3. Architectural Decisions

### 3.1 Decision 1: Task as an Abstract Processing Unit Decoupled from Concurrency Backend

#### Context
A `Task` represents a logical stage in an ETL pipeline (`:extract`, `:transform`, or `:load`). Initially, Rettle executed tasks concurrently within standard Ruby threads. However, different ETL workloads exhibit different performance characteristics:
* I/O-bound pipelines benefit from lightweight threads.
* CPU-heavy transformations (e.g., intensive parsing, compression, cryptography) are constrained by Ruby's Global VM Lock (GVL) when running on threads, and benefit from multi-process (`fork`) or actor-based (`Ractor`) execution.

#### Decision
We decouple the **Task Definition** (processing block, streaming I/O API, and domain helper modules) from the **Execution Backend**:
1. **Interface Stability**: Developers define tasks using a unified DSL (`etl.task`, `each_recv`, `send`) and type-specific helpers (`TaskCommon`, `TaskExtract`, `TaskTransform`, `TaskLoad`).
2. **Current Baseline**: Tasks run as independent Ruby `Thread` instances managed via `Task#run`.
3. **Pluggable Architecture**: The concurrency execution model is treated as a swappable execution strategy. Future backends such as `fork` or `Ractor` require separate design, including Task/Network combinations and any changes to task definitions or data processing.

#### Consequences
* **Positive**:
  * Clean separation of concerns between business ETL logic and execution mechanics.
  * Provides a common interface for the current thread-based execution.
  * Supports concurrent workers for the current thread-based execution.
* **Negative / Trade-offs**:
  * Compatibility with future backends is not guaranteed. Forking a multithreaded host and interactions with native libraries require particular care; OS support and Task/Network combinations remain undecided.

---

### 3.2 Decision 2: Bounded Inter-Task Communication and Built-in Backpressure

#### Context
Pipelines stream data continuously from extract tasks through multiple transform stages to load targets. If upstream extract or transform tasks generate data faster than downstream consumers can process it, unbounded buffers would lead to memory bloat and potential process crashes (Out of Memory).

#### Decision
All inter-task communication is abstracted through the `Rettle::Network` channel layer:
1. **Bounded Buffer**: By default, in-memory channels utilize Ruby's `SizedQueue` with a fixed buffer size (`QUEUE_SIZE = 256`, configurable).
2. **Automatic Backpressure**: When a downstream queue reaches capacity, the destination task's `Task#send` call blocks automatically until space becomes available.
3. **IPC Channel Support**: For scenarios spanning process boundaries or file-descriptor-based communication, `Network` provides an alternative `:pipe` mode using Unix `IO.pipe` with hex-encoded `Marshal` serialization.
4. **Lifecycle Signaling**: Upstream tasks signal stream completion by closing downstream network channels upon successfully completing their execution block, which delivers an explicit end-of-stream signal (`nil`) to downstream `Task#each_recv` iterators. When an upstream task exits with an exception, EOF is withheld and downstream channels are cancelled/aborted to prevent downstream consumers from treating truncated input as successful completion.

#### Consequences
* **Positive**:
  * Constant, bounded memory footprint regardless of stream size or rate mismatches.
  * Backpressure is handled transparently by the runtime without explicit flow-control logic in user code.
  * Straightforward serialization model supporting both in-memory and inter-process channels.
* **Negative / Trade-offs**:
  * High-frequency small-object serialization over `:pipe` incurs CPU serialization overhead compared to in-memory queues.

---

### 3.3 Decision 3: Fail-Fast Supervision with Channel Cancellation and Library Exception Propagation

#### Context
In a distributed or concurrent ETL pipeline, if an individual task fails while peer tasks continue running, downstream tasks may receive partial data and proceed to post-stream processing (such as batch cleanup, metric generation, or logical deletion sweeps) under the false assumption that all data was received. While the framework cannot roll back external side-effects already committed by tasks prior to failure, it must ensure fail-fast cancellation so that downstream tasks do not act upon partial streams as if they were complete. Furthermore, when Rettle is embedded inside application background workers (such as ActiveJob or Solid Queue), terminating via `exit` kills the entire worker process and prevents retry mechanisms or error tracking from functioning.

#### Decision
Rettle implements a fail-fast supervision model with channel cancellation and full exception propagation:
1. **Supervisor Monitoring & Event Signaling**: The pipeline supervisor monitors worker execution and events (supporting IPC watchdog pipe alerting when running in multi-process environments).
2. **Immediate Alerting & Channel Cancellation**: When an unhandled exception occurs inside any task's execution block, the failure is reported to the supervisor, and active network channels are cancelled (`close_reader`/abort) so that downstream readers immediately observe the abort rather than receiving a normal EOF (`nil`).
3. **Fail-Fast Termination & Re-raising**: The main supervisor immediately halts peer tasks (killing active worker threads/processes) and re-raises the original exception to the caller of `Rettle#run` / `run!`.
4. **No Library `exit`**: The library avoids invoking `Kernel.exit`, behaving as a well-disciplined Ruby library that yields failure control to the enclosing application.
5. **Non-Transactional External State Boundary**: While fail-fast cancellation guarantees that downstream tasks do not run post-processing sweeps on truncated data, authors manage any external mutations performed before the abort.

#### Consequences
* **Positive**:
  * Prevents downstream tasks from executing post-processing or sweeps on partial data when upstream producers fail.
  * Integrates seamlessly with Rails / ActiveJob retry policies, error monitoring (Sentry, Honeybadger), and test suites.
  * Provides a consistent supervision contract adaptable from current thread workers to future multi-process backends.
* **Negative / Trade-offs**:
  * Does not roll back external side-effects already performed prior to task failure; idempotency and compensation remain user responsibilities.
  * Does not support isolated in-flight task retry inside the running pipeline; a task failure aborts the pipeline run, delegating retry to the pipeline orchestration layer.

---

### 3.4 Decision 4: Thread Safety and Process-Global State Hygiene

#### Context
In concurrent Ruby environments—especially multi-threaded background job workers like Solid Queue or parallel test runners—the current working directory (`Dir.pwd`) is a process-global resource shared by all threads.
Previously, `TaskExtract#download` and `TaskExtract#git_clone` used `Dir.chdir(dir)`. When multiple jobs execute concurrently in different threads of the same process, altering `Dir.chdir` causes catastrophic race conditions, corrupting relative path resolution across independent jobs. Furthermore, including helper modules at the class level (`Task.include`) pollutes the `Task` class across instances.

#### Decision
1. **Elimination of `Dir.chdir`**: Completely remove all invocations of `Dir.chdir` across `TaskExtract#download`, `after_download`, and `git_clone`.
2. **Explicit Directory Targeting**:
   * File operations must compute full paths explicitly using `File.join(dir, ...)`.
   * Git operations must use the directory flag `git -C <dir>` rather than changing directories before running git commands.
   * Archive decompression (ZIP, `.tar.gz`) must extract directly into the target directory without modifying the process working directory.
3. **Instance-Level Module Attachment**: Attach type-specific behavior dynamically to individual task instances via `extend` in `Task#initialize`, ensuring zero class-level mutation or pollution.

#### Consequences
* **Positive**:
  * Full thread safety when running multiple concurrent pipelines within a single multi-threaded process.
  * Safe for integration into Solid Queue, Sidekiq, and parallel test runners.
  * Clean object model without class pollution.
* **Negative / Trade-offs**:
  * All external commands and path resolutions must be authored with explicit destination flags.

---

### 3.5 Decision 5: Robust Streaming Downloader and Cache Strategy

#### Context
The default downloader initially relied on `Net::HTTP.get(uri)`, which reads the entire response into an in-memory string. For large ETL datasets (hundreds of megabytes to gigabytes), this leads to high memory spikes and out-of-memory (OOM) process kills. Additionally, network instability, HTTP redirects (e.g., S3 pre-signed URLs returning 301/302), and redundant re-downloading of unchanged datasets posed reliability and performance issues.

#### Decision
1. **Disk Streaming**: Implement `default_downloader` using `Net::HTTP` chunked streaming (`request_get` + `read_body`) writing directly to temporary and target files, maintaining a near-zero memory footprint regardless of file size.
2. **Network Resilience**:
   * Automatically follow HTTP redirects (301, 302, 307, 308) up to a configurable maximum limit (e.g., 5 hops).
   * Support explicit open and read timeouts.
   * Provide simple retry logic for transient network glitches.
3. **Conditional Requests & Metadata Extraction**:
   * Collect and return download metadata (e.g., `etag`, `last_modified`, `content_length`, `sha256`).
   * Support conditional HTTP requests using `If-None-Match` and `If-Modified-Since`. When an HTTP 304 (Not Modified) response is received, the downloader signals that the target is current, enabling the pipeline to skip redundant downloading, extraction, and downstream processing.
4. **Archive Extensibility**:
   * Support standard archive formats (ZIP, `.tar.gz`, `.gz`) extracted cleanly to the target directory.

#### Consequences
* **Positive**:
  * Predictable, bounded memory consumption even when ingesting massive data files.
  * Resilience against common network and redirect scenarios.
  * Significant bandwidth and compute savings through HTTP 304 caching.
* **Negative / Trade-offs**:
  * Requires downstream tasks to support conditional execution or early-exit signals when a download is skipped via cache.

---

### 3.6 Decision 6: Task parameters and emitted results

Task parameters are copied and frozen. `etl.task` returns a result handle. Workers call `task.emit` to append Marshal-copied values to that logical task's results; the block return value is ignored. After a successful run `values` returns the task's emitted values as an array. Values are unavailable before or during a run and after failure. A new run replaces them, and order across workers is unspecified. Results are held in memory; process execution requires separate design.

### 3.7 Decision 7: Task Execution Boundary & Declarative Topology

#### Context
In earlier designs, pipeline wiring was often coupled with task execution logic, or required imperative connection definitions (e.g., inline `etl.connect` calls) that referenced outer pipeline instances. This created tight coupling between the execution code and pipeline topology, impaired task reusability, and introduced fragile variable capture inside task blocks.

#### Decision
1. **Task Execution Boundary**:
   * Use the provided block parameter (`task`) for pipeline data flow and configuration.
   * Authors should avoid outer pipeline references and inline connection calls; Ruby allows closure captures and Rettle does not enforce isolation.
2. **Declarative Connection Wiring via `to:`**:
   * Tasks declare downstream connection targets directly on their definition using `to:` (e.g., `etl.task :extract, 'task0', to: 'task1'`).
   * **Auto-Connect**: When `to:` is omitted, tasks are automatically connected sequentially in the exact order they are declared (`task_1 -> task_2 -> ... -> task_n`), regardless of task types (e.g., supporting direct `extract -> load`).
   * **Fan-In (Multiplexing)**: Multiple upstream tasks declare the same downstream target in `to:`, and the engine routes all items into that downstream task's unified input channel.
   * **Fan-Out (Branching & Routing)**: A task declares multiple targets via an array `to: ['target_a', 'target_b']`. Inside the task block, items are routed specifically via `task.send(data, to: 'target_a')` or broadcast to all downstream targets via `task.send(data)`.
3. **Ahead-of-Time DAG Resolution**:
   * All network channels, buffers, and routing tables are wired and validated ahead of time prior to starting task workers, eliminating runtime connection reconfiguration.

#### Consequences
* **Positive**:
  * Task logic can be written independently of pipeline wiring; authors must manage external dependencies.
  * Pipeline authoring is concise and declarative, eliminating boilerplate connection blocks.
  * Ahead-of-time DAG resolution detects cycles, missing targets, or configuration errors before any task starts executing.
* **Negative / Trade-offs**:
  * Dynamically altering pipeline topology at runtime during execution is not supported.

---

### 3.8 Decision 8: Transparent Message Wrapping (`Rettle::Message`)

> [!NOTE]
> Detailed architectural decisions for message encapsulation, multi-hop lineage, lifecycle propagation, and collision resolution are consolidated in [Message Subsystem ADR (`docs/message/adr.md`)](../message/adr.md).

#### Context
In complex DAG pipelines—particularly those involving multiplexed fan-in or multi-target fan-out—downstream tasks often need to determine the origin of incoming data items (e.g., which source task emitted the record). Previously, users had to manually wrap payloads into custom hashes or metadata containers, which created boilerplate and broke downstream method access expectations.

#### Decision
1. **Transparent Delegation**:
   * Senders continue passing raw domain objects or hashes to `task.send(data)`.
   * The network layer automatically encapsulates each item in a `Rettle::Message` object implemented using Ruby's delegator pattern (`SimpleDelegator`).
2. **Seamless Receiver Ergonomics**:
   * Downstream consumers in `task.each_recv do |data|` access the payload directly through transparent method delegation (e.g., `data[:key]`, `data.id`).
   * Metadata methods provided by the wrapper are accessible without unwrapping:
     * `data.from`: The string name of the upstream task that sent the item.
     * `data.raw`: The underlying unwrapped raw payload object.

#### Consequences
* **Positive**:
  * Complete provenance tracking across all pipeline stages without requiring manual user wrapping or boilerplate.
  * Fully backwards-compatible with existing downstream code expecting direct payload method calls.
* **Negative / Trade-offs**:
  * Minor memory allocation overhead for delegator wrapper instances.
  * If the underlying payload object defines `.from` or `.raw`, the wrapper's methods will shadow them; consumers can access `data.raw` to interact directly with the unwrapped payload if necessary.

---

### 3.9 Decision 9: Task Worker Pools & Automatic Load Balancing (Competing Consumers)

#### Context
In high-throughput ETL pipelines, individual tasks—such as CPU-intensive parsing, decompression, or third-party API enrichment—often become execution bottlenecks. Previously, scaling such stages required pipeline authors to manually declare duplicate tasks (e.g., `task_1`, `task_2`, ..., `task_n`) and manually partition items across them, creating excessive boilerplate, brittle wiring, and poor load balancing when item processing times fluctuated.

#### Decision
1. **Task Worker Pools via `workers:`**:
   * Allow any task definition to specify concurrent workers via `workers: N` (or `workers: :cpu` based on available CPU cores), defaulting to `workers: 1`:
     ```ruby
     etl.task :transform, 'parse_items', workers: 4, to: 'load_data' do |task|
       task.each_recv do |item|
         task.send(heavy_transform(item))
       end
     end
     ```
   * The runtime spawns N concurrent worker execution contexts (threads or processes) running the identical task block.
2. **Competing Consumers (Work-Stealing)**:
   * All workers of a given task share the same inbound bounded channel. Workers concurrently pull incoming items on demand, naturally balancing workload across fast and slow items.
   * **1:N Distribution**: A single upstream task sends items to a downstream task with N workers; workers compete for incoming items.
   * **N:M Processing**: N upstream workers concurrently send to a downstream task with M workers.
   * **N:1 Aggregation**: N upstream workers send items to a single downstream task (e.g., a database loader), which receives all records without lock contention or custom merging.
3. **Transparent Senders & Coordinated EOF**:
   * Senders remain completely agnostic to downstream worker counts, calling simply `task.send(data)`.
   * For an upstream task with N workers, the engine transmits an EOF signal to downstream channels only after all N upstream workers have completed successfully. If any upstream worker fails, EOF is withheld and downstream channels are cancelled.
   * When downstream workers consume the EOF marker and drain remaining buffer items, all M workers terminate cleanly.

#### Consequences
* **Positive**:
  * Trivial horizontal scalability for bottleneck tasks with a single configuration parameter (`workers:`).
  * Dynamic, automatic load balancing without manual partitioning or routing algorithms.
  * Unifies 1:N dispatching, N:M processing, and N:1 aggregation under a single consistent abstraction.
* **Negative / Trade-offs**:
  * Processing order across parallel workers is non-deterministic (inherent to concurrent queue consumption).
  * Additional thread/process resources are allocated per worker.

---

## 4. References

* **Subsystem Requirements**: [docs/task/prd.md](prd.md)
* **Framework Architecture Decisions**: [docs/adr.md](../adr.md) (ADR-005, ADR-006, ADR-007)
* **Implementation**:
  * `lib/rettle/task.rb` (Task lifecycle, execution, and worker management)
  * `lib/rettle/task_common.rb`, `lib/rettle/task_extract.rb`, `lib/rettle/task_transform.rb`, `lib/rettle/task_load.rb`
  * `lib/rettle/network.rb` (Channel abstractions, message wrapping, and backpressure)
