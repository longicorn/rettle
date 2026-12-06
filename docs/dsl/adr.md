# Architecture Decision Records (ADR) - Rettle DSL Subsystem

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](adr.ja.md)

* **Status**: Accepted
* **Date**: 2026-11-30
* **Deciders**: Rettle Core Contributors
* **Consulted**: `docs/dsl/prd.md`, `docs/adr.md`, `docs/task/adr.md`, `docs/network/adr.md`, `docs/message/adr.md`, `docs/logger/adr.md`, `docs/report/adr.md`

This document records the architectural and design decisions established for the DSL (Domain Specific Language) subsystem within the Rettle ETL framework.

Prior to this document, pipeline definitions relied on procedural methods that tightly coupled task business logic with pipeline orchestration. This subsystem formalizes the declarative builder pattern, task execution boundaries, definition-order auto-connect, ahead-of-time static DAG validation, and worker pool scaling syntax.

---

## Decision Summary

| Decision Area | Chosen Approach | Primary Rationale |
| :--- | :--- | :--- |
| **DSL Architecture** | Instance API (`Rettle.new`, `etl.task`) | Separates definition from execution. |
| **Task Execution Boundaries** | Task Execution Boundary (`\|task\|`) | Separates topology declaration while leaving external-state safety to authors. |
| **Pipeline Topology Wiring** | Declarative `to:` Option with Definition-Order Auto-Connect | Drastically eliminates boilerplate for linear pipelines (`task_1 -> task_2 -> ... -> task_n`) while providing uniform declarative syntax for fan-in and fan-out topologies. |
| **Topology Verification** | Ahead-of-Time Static DAG Compilation & Integrity Validation | Catches cycle deadlocks, dangling references, duplicate task names, and disconnected islands prior to resource allocation or streaming execution. |
| **Concurrency Scaling** | Declarative Worker Pool Configuration (`workers: N \| :cpu`) | Enables horizontal scaling directly on task declarations, seamlessly binding to downstream channels and competing consumer pools without manual partitioning. |

---

## ADR-DSL-001: Instance-oriented pipeline definition

### Status
Accepted

### Decision
Use `etl = Rettle.new` and register tasks with `etl.task`. The first `etl.run` validates and compiles the graph before starting workers or allocating channels. Later runs reuse the compiled definition; adding tasks after compilation is rejected. Task blocks retain normal Ruby lexical scope.

---

## ADR-DSL-002: Task Execution Boundary and Author Responsibility

### Status
Accepted; revised 2026-11-30.

### Context
Separating topology from execution avoids wiring tasks procedurally. Ruby blocks are closures and may still access outer variables, constants, globals and other shared state. A block parameter alone cannot enforce memory isolation.

### Decision
Declare topology outside task blocks. Supply `task` for `send`, `each_recv`, `params`, `logger`, `report` and `emit`. Authors should avoid captured mutable state and outer pipeline references; if they deliberately share state, they must manage synchronization and backend-specific behavior. Rettle does not prohibit or sandbox external access. Compiled topology cannot be modified during execution.

### Consequences
This API supports reusable task logic but does not guarantee race freedom, process isolation or identical behavior across execution backends. Authors must review their code and dependencies for those properties.

---

## ADR-DSL-003: Declarative Topology Specification (`to:`) & Definition-Order Auto-Connect

### Status
Accepted

### Context
ETL pipelines predominantly follow two data-flow patterns:
1. Linear sequences: `Extract -> Transform_1 -> Transform_2 -> Load`.
2. Branching DAGs: Fan-in (multiple data sources feeding a shared aggregator) and fan-out (splitting data streams to an audit log and a database sink).

Procedural wiring (`connect 'task_a', 'task_b'`) resulted in excessive boilerplate for standard linear pipelines and separated connection intent from task declaration.

### Decision
Standardize on the `to:` keyword argument on `etl.task` with **Definition-Order Auto-Connect**:

1. **Definition-Order Auto-Connect (`to: nil`)**:
   * When `to:` is omitted, the task is automatically wired to the immediately subsequent task in chronological definition order:
     ```ruby
     etl = Rettle.new
     etl.task :extract, 'read'     # -> auto-connects to 'transform'
     etl.task :transform, 'clean'  # -> auto-connects to 'write'
     etl.task :load, 'write'       # -> terminal sink
     ```
   * Auto-connect operates purely on definition order regardless of task archetype (e.g., `extract -> load` without transform is valid).
   * The final task in the definition without an explicit `to:` is treated as a terminal sink.

2. **Declarative Fan-In (Multiplexing)**:
   * Multiple upstream tasks specify the same downstream target in their `to:` attribute:
     ```ruby
     etl.task :extract, 'stream_a', to: 'merge'
     etl.task :extract, 'stream_b', to: 'merge'
     etl.task :transform, 'merge'
     ```
   * Downstream consumers receive incoming messages wrapped in `Rettle::Message` with transparent origin identification (`data.from`).

3. **Declarative Fan-Out (Routing & Broadcasting)**:
   * An array of target names specifies downstream branches:
     ```ruby
     etl.task :transform, 'filter', to: ['audit', 'sink']
     ```
   * Senders can broadcast to all downstream targets via `task.send(data)` or direct records to a specific target via `task.send(data, to: 'audit')`.

### Consequences
* **Positive**:
  * Eliminates 100% of connection boilerplate for common linear pipelines.
  * Unifies single routing, fan-in, and fan-out under a single, intuitive keyword argument (`to:`).
  * Makes pipeline topology visually inspectable directly from task definitions.
* **Negative / Trade-offs**:
  * When mixing auto-connect with explicit `to:` jumps, developers must understand that auto-connect applies only between consecutive tasks where `to:` is omitted.

---

## ADR-DSL-004: Ahead-of-Time Static DAG Compilation & Integrity Validation

### Status
Accepted

### Context
In distributed or multi-threaded streaming systems, discovering topological errors at runtime leads to severe operational failures:
* Circular dependencies cause silent deadlocks where upstream tasks block on full channels waiting for downstream consumers.
* Dangling targets (typos in task names) cause unexpected routing errors or data loss mid-stream.
* Disconnected subgraphs create stranded worker threads and leaked memory buffers.

Catching these errors during pipeline execution after resources have been allocated is unacceptable.

### Decision
Validate the DAG at compilation during the first `run`, before allocating channels or starting workers:

```
[Builder Declarations] ──► [Topology Graph] ──► [Static DAG Validator]
                                                       │
                           ┌───────────────────────────┴───────────────────────────┐
                           ▼                                                       ▼
                     [Valid DAG]                                            [Invalid Graph]
                           │                                                       │
                           ▼                                                       ▼
                [Compiled Pipeline]                                   Raise Domain Exception:
                - Ready for #run                                      - DuplicateTaskError
                                                                      - UndefinedTaskError
                                                                      - CyclicDependencyError
                                                                      - DisconnectedGraphError
```

1. **Duplicate Detection**: Validates that all task identifiers within the pipeline are unique, raising `Rettle::DSL::DuplicateTaskError`.
2. **Referential Integrity**: Validates that all targets specified in `to:` exist in the registered task registry, raising `Rettle::DSL::UndefinedTaskError`.
3. **Cycle Detection**: Validates that the directed graph contains zero cycles using topological sorting (Kahn's or Tarjan's algorithm), raising `Rettle::DSL::CyclicDependencyError` with the explicit cycle cycle path (e.g. `task_a -> task_b -> task_c -> task_a`).
4. **Reachability & Connectedness**: Validates that no disconnected task islands exist, raising `Rettle::DSL::DisconnectedGraphError`.
5. **Fail-Fast Semantics**: Compilation immediately fails before thread creation, channel allocation, or network initialization.

### Consequences
* **Positive**:
  * Absolute guarantee of topological correctness before a single thread is spawned or a single byte is streamed.
  * Clear, actionable diagnostic errors pinpointing exact task names and circular paths.
  * Zero runtime overhead: topological analysis is completely bypassed during active data streaming.
* **Negative / Trade-offs**:
  * Dynamic, runtime-evolving topologies are deliberately unsupported.

---

## ADR-DSL-005: Declarative Task Worker Pool Concurrency Specification (`workers:`)

### Status
Accepted

### Context
In ETL workflows, individual stages often become processing bottlenecks (e.g., CPU-intensive parsing or external API requests). Previously, scaling a stage required manually creating multiple duplicate tasks and configuring fan-out/fan-in wiring.

The core architecture (ADR-007, ADR-NET-009, ADR-TASK-009) established task worker pools utilizing competing consumers over shared channels. The DSL must expose this scaling capability cleanly and declaratively.

### Decision
Expose concurrency worker scaling directly as an optional parameter on `etl.task`:
```ruby
etl.task :transform, 'heavy_enrichment', workers: 4 do |task|
  task.each_recv do |item|
    # Scaled across 4 concurrent workers pulling from the shared input channel
  end
end
```
1. **Parameter Syntax**:
   * Accepts positive integers: `workers: 4`.
   * Accepts `:cpu`: `workers: :cpu` (automatically resolves to the host machine's hardware core count).
   * Defaults to `workers: 1` (single worker thread).
2. **Zero-Configuration Competing Consumers**:
   * Upstream tasks send to the logical task channel without needing to know the downstream worker count.
   * The runtime spawns `N` independent worker instances executing the identical block concurrently.
   * Work is balanced dynamically via channel pull contention (work-stealing).
3. **Worker Identification Context**:
   * Each worker automatically inherits an indexed logging and reporting context (`[Rettle][transform:heavy_enrichment#0]`, `#1`, etc.).

### Consequences
* **Positive**:
  * Eliminates manual task cloning and complex multiplexing boilerplate.
  * Horizontal concurrency scaling becomes a single-line declarative configuration.
  * Clean separation between functional transformation logic and concurrency tuning.
* **Negative / Trade-offs**:
  * Each worker has its own `task` instance. Instance variables on the block’s lexical `self` and other captured state may be shared; authors must synchronize access.

---

## References & Alignment

* **Root Architecture**: [docs/adr.md](../adr.md#adr-006-declarative-dsl-task-isolation--transparent-message-wrapping) (ADR-005, ADR-006, ADR-007)
* **DSL PRD**: [docs/dsl/prd.md](prd.md)
* **Task Subsystem ADR**: [docs/task/adr.md](../task/adr.md)
* **Network Subsystem ADR**: [docs/network/adr.md](../network/adr.md)
* **Message Subsystem ADR**: [docs/message/adr.md](../message/adr.md)
* **Logger Subsystem ADR**: [docs/logger/adr.md](../logger/adr.md)
* **Report Subsystem ADR**: [docs/report/adr.md](../report/adr.md)
