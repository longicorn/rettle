# Product Requirements Document (PRD) - Rettle DSL Subsystem

[日本語 (Japanese)](prd.ja.md)

## Primary definition form

Create a pipeline with `etl = Rettle.new`, then register tasks with `etl.task`. The first `etl.run` compiles and validates the DAG before allocating channels or starting workers. Subsequent runs reuse the compiled definition; task registration after compilation is rejected. Lifecycle callbacks and results are available on the instance.

## 1. Overview & Objectives

### 1.1 Overview
The DSL (Domain Specific Language) subsystem provides the primary declarative, developer-facing interface for defining and wiring ETL pipelines in Rettle. Built around `Rettle.new` and `etl.task`, it allows developers to declare tasks, configure horizontal worker scaling, and establish pipeline data flow topologies intuitively and reliably without writing procedural glue code.

### 1.2 Purpose & Context
In earlier iterations of Rettle, pipeline definitions relied on procedural methods that coupled task execution logic with pipeline orchestration. This coupling introduced several architectural limitations:
* **Outer Context Captures**: Task blocks frequently captured external pipeline variables or invoked mutable outer methods, breaking context isolation and hindering thread/process distribution.
* **Manual & Fragile Wiring**: Connections between tasks were declared procedurally after task definitions, making complex topologies (fan-in, fan-out) verbose and prone to wiring errors.
* **Lack of Ahead-of-Time Static Validation**: Pipeline topology errors (such as cyclic dependencies or dangling task references) were discovered only at runtime during execution or channel communication.
* **Verbosity for Common Patterns**: Simple linear pipelines (`Extract -> Transform -> Load`) required explicit connection calls for every stage.

The DSL subsystem resolves these problems by providing:
1. **Declarative Task Registration (`etl.task`)**: A unified, clean interface to register tasks with their role, name, concurrency, and parameters.
2. **Declarative Topology Specification (`to:`)**: Direct declaration of downstream connections on task definitions, supporting single targets and fan-out arrays.
3. **Definition-Order Auto-Connect**: Automatic sequential wiring (`task_1 -> task_2 -> ... -> task_n`) when `to:` is omitted, drastically reducing boilerplate for common linear pipelines.
4. **Ahead-of-Time DAG Compilation & Validation**: Static graph validation (cycle detection, dangling target detection, reachability verification) performed before any task thread or communication channel is spawned.
5. **Task Execution Boundary**: Task blocks receive `task` for pipeline data flow. Ruby closures can access outer state; authors are responsible for avoiding unsafe sharing.

---

## 2. Architecture & Specifications

### 2.1 Pipeline Definition Interface (`Rettle.new`)

Pipelines are declared using the instance API `Rettle.new`:

```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'fetch_data' do |task|
  # Task execution logic
end

etl.task :transform, 'clean_data' do |task|
  # Task execution logic
end

etl.task :load, 'save_db' do |task|
  # Task execution logic
end

pipeline.run(network: :queue)
```

#### Key Architecture Characteristics:
* **Separation of Definition from Execution**: Task registration stores definitions without starting threads or opening channels.
* **Explicit receiver**: Task declarations use the `etl` instance without changing Ruby lexical scope.
* **Immutable Compilation**: The first `run` validates and compiles the definitions before execution.

### 2.2 Task Registration Interface (`etl.task`)

Tasks are defined via the `etl.task` method:

```ruby
etl.task(type, name, to: nil, workers: 1, params: {}) do |task|
  # Execution block
end
```

#### Parameters:
* **`type`** (`Symbol`): The task archetype (`:extract`, `:transform`, `:load`). Extends the task instance with role-specific routines (e.g., `download` for `:extract`, `export` for `:load`).
* **`name`** (`String` | `Symbol`): Unique identifier for the task within the pipeline. Normalized internally to a String.
* **`to`** (`String` | `Symbol` | `Array<String|Symbol>` | `nil`, default: `nil`): Downstream connection target(s).
* **`workers`** (`Integer` | `Symbol`, default: `1`): Concurrency level for horizontal worker scaling. Accepts a positive integer (e.g., `workers: 4`) or `:cpu` to match available hardware cores.
* **`params`** (`Hash`, default: `{}`): Task-specific parameters and configuration passed immutably to the task instance accessible via `task.params`.
* **Block** (`&block`): The executable body of the task. Yields a single parameter `task` (`Rettle::Task`).

#### Task Authoring and External State:
* Use the yielded `task` parameter for pipeline data flow, logging, configuration and reporting. Declare topology outside the execution block.
* Ruby blocks can capture outer variables and access shared state. Rettle does not prevent this; authors must avoid unsafe mutable sharing or provide appropriate synchronization.

### 2.3 Topology Declaration & Routing Semantics

Rettle supports three primary topology wiring mechanisms through the DSL:

#### 1. Automatic Sequential Wiring (Auto-Connect)
When the `to:` option is omitted (`to: nil`), the task is automatically wired to the next task in the exact order of declaration:
```ruby
etl = Rettle.new
etl.task :extract, 'step_1' # -> automatically connected to step_2
etl.task :transform, 'step_2' # -> automatically connected to step_3
etl.task :load, 'step_3' # Terminal sink (last task without to:)
```
* **Agnostic to Task Type**: Auto-connect connects consecutive tasks regardless of whether they follow `:extract -> :transform -> :load` or direct `:extract -> :load`.
* **Terminal Sink**: The last declared task without a `to:` option is designated as a terminal sink (no outgoing channels).

#### 2. Explicit Single Target & Fan-In (Multiplexing)
When a single target is declared via `to: 'target'`, data is routed exclusively to that target. Multiple upstream tasks specifying the same downstream target create a **fan-in (multiplexing)** topology:
```ruby
etl = Rettle.new
etl.task :extract, 'source_a', to: 'consolidate'
etl.task :extract, 'source_b', to: 'consolidate'

etl.task :transform, 'consolidate', to: 'db_sink' do |task|
  task.each_recv do |data|
    # Ingests multiplexed data from both source_a and source_b
    # Origin is inspectable via data.from
  end
end

etl.task :load, 'db_sink'
```

#### 3. Fan-Out (Targeted Routing & Broadcasting)
When multiple targets are declared as an array (`to: ['target_a', 'target_b']`), the task establishes downstream channels to all named targets:
```ruby
etl = Rettle.new
etl.task :transform, 'router', to: ['audit_log', 'db_load'] do |task|
  task.each_recv do |data|
    if data[:critical]
      # Broadcast to all targets (audit_log and db_load)
      task.send(data)
    else
      # Route specifically to one target
      task.send(data, to: 'db_load')
    end
  end
end
```

### 2.4 Ahead-of-Time DAG Validation & Compilation

Before any execution occurs, the DSL compiler validates the graph topology against strict integrity rules:

```
[DSL Declaration Block]
         │
         ▼
[Graph Model Construction] ──► [Static DAG Validator]
                                      │
           ┌──────────────────────────┴──────────────────────────┐
           ▼                                                     ▼
     [Validation Pass]                                   [Validation Fail]
           │                                                     │
           ▼                                                     ▼
[Compiled Pipeline Object]                           [Raise Static DAG Error]
(Ready for pipeline.run)                             - CyclicDependencyError
                                                     - UndefinedTaskError
                                                     - DuplicateTaskError
                                                     - DisconnectedGraphError
```

#### Validation Rules:
1. **Uniqueness**: Task names must be unique within the pipeline. Duplicate task names raise `Rettle::DSL::DuplicateTaskError`.
2. **Referential Integrity (No Dangling References)**: Every target specified in a `to:` option must correspond to a registered task name. Unresolved targets raise `Rettle::DSL::UndefinedTaskError`.
3. **Acyclicity (Cycle Detection)**: The topology must form a Directed Acyclic Graph (DAG). Any circular reference (e.g., `A -> B -> C -> A`) is detected via Tarjan's or Kahn's algorithm and raises `Rettle::DSL::CyclicDependencyError` with the cycle path.
4. **No Disconnected Subgraphs (Reachability)**: Every task must have at least one incoming or outgoing connection, unless the pipeline contains only a single standalone task. Disconnected islands raise `Rettle::DSL::DisconnectedGraphError`.
5. **Worker Pool Validation**: `workers:` must be a positive integer or `:cpu`. Invalid configurations raise `ArgumentError`.

### 2.5 Pipeline Execution Interface

Compilation produces a configured, runnable `Rettle::Pipeline` instance:

```ruby
pipeline = Rettle.new
etl = pipeline
# ... tasks ...

# Execution
results = pipeline.run(
  network: :queue,       # Channel backend (:queue or :pipe)
  queue_size: 256,       # Buffer size for SizedQueue
  logger: custom_logger, # Optional custom logger
  reporter: custom_rep   # Optional custom reporter
)
```

---

## 3. Domain Model & Ubiquitous Language

| Concept | Ruby Name / Construct | Description |
| :--- | :--- | :--- |
| **DSL Entry Point** | `Rettle.new` | Creates an instance for task registration and execution. |
| **Pipeline Builder** | `Rettle::DSL::Builder` | Internal object collecting task definitions and wiring. |
| **Task Definition** | `Rettle::DSL::TaskDefinition` | Value object encapsulating user-supplied task configuration (`type`, `name`, `to`, `workers`, `params`, `block`). |
| **Topology** | `Rettle::DSL::Topology` | Directed graph structure representing task nodes and directed communication edges. |
| **Auto-Connect** | `Auto-Connect` | Implicit sequential edge creation between consecutively defined tasks when `to:` is omitted. |
| **DAG Validator** | `Rettle::DSL::DAGValidator` | Static analysis engine checking for cycles, dangling targets, and disconnected nodes. |
| **Compiled Pipeline** | `Rettle::Pipeline` | Fully validated, immutable execution plan ready to spawn task channels, worker threads, and watchdog monitors upon `.run`. |
| **Cyclic Dependency Error** | `Rettle::DSL::CyclicDependencyError` | Exception raised when a circular loop is detected in the pipeline topology. |
| **Undefined Task Error** | `Rettle::DSL::UndefinedTaskError` | Exception raised when a `to:` target does not match any registered task. |

---

## 4. Requirements

### 4.1 Functional Requirements

* **FR-DSL-001 (Declarative Definition)**: The framework MUST provide `Rettle.new` and `etl.task` as the primary pipeline definition interface.
* **FR-DSL-002 (Unified Task Method)**: The builder MUST provide `etl.task(type, name, to: nil, workers: 1, params: {}, &block)` for registering tasks of types `:extract`, `:transform`, and `:load`.
* **FR-DSL-003 (Auto-Connect Sequential Wiring)**: When `to:` is omitted, the framework MUST automatically connect the task to the next declared task in chronological definition order.
* **FR-DSL-004 (Explicit Routing & Multiplexing)**: The `to:` option MUST support a single target (String or Symbol) or an array of targets for fan-out. Multiple tasks pointing to the same target MUST be treated as fan-in multiplexing.
* **FR-DSL-005 (Ahead-of-Time DAG Validation)**: Before executing any task logic or allocating resources, the framework MUST statically validate:
  * No duplicate task names (`DuplicateTaskError`).
  * All `to:` targets exist (`UndefinedTaskError`).
  * No circular dependencies exist (`CyclicDependencyError`).
  * No disconnected nodes exist (`DisconnectedGraphError`).
* **FR-DSL-006 (Task Execution Boundary)**: The execution block MUST receive a `task` parameter for pipeline operations. External state remains accessible; authors are responsible for its safe use.
* **FR-DSL-007 (Worker Pool Specification)**: The `workers:` parameter MUST accept positive integers or `:cpu`, propagating horizontal scaling requirements directly to task instantiation and channel topology.
* **FR-DSL-008 (Executable Pipeline Object)**: `Rettle.new` MUST return an object supporting `run` with configurable network and monitoring options.

### 4.2 Non-Functional Requirements

* **NFR-DSL-001 (Zero Runtime Overhead During Streaming)**: All topology parsing, auto-connect wiring, and DAG validation MUST be performed ahead of time during definition/compilation, adding zero overhead to high-throughput data streaming.
* **NFR-DSL-002 (Clear & Actionable Error Messages)**: Topology validation failures MUST provide explicit diagnostic details (e.g., displaying the full cycle path: `task_a -> task_b -> task_c -> task_a`).
* **NFR-DSL-003 (Thread Safety)**: Pipeline compilation MUST produce immutable graph descriptors safe to execute across concurrent threads or process workers.
* **NFR-DSL-004 (Clean Namespace & No Monkey Patching)**: The DSL MUST NOT pollute Ruby core classes or introduce global method overrides.

---

## 5. User Scenarios & Code Examples

### Scenario 1: Standard Linear Pipeline with Auto-Connect
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'download_csv' do |task|
  task.download(url: 'https://example.com/data.zip', dir: '/tmp/data').each do |file|
    CSV.foreach(file, headers: true) { |row| task.send(row.to_h) }
  end
end

etl.task :transform, 'sanitize_records' do |task|
  task.each_recv do |record|
    record[:email] = record[:email].to_s.strip.downcase
    task.send(record)
  end
end

etl.task :load, 'insert_db' do |task|
  task.export(size: 1000) do |batch|
    User.insert_all(batch)
  end
end

pipeline.run
```

### Scenario 2: Fan-in Multiplexing with Lineage Inspection
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'crm_source', to: 'normalize' do |task|
  CRM.each_customer { |c| task.send(c) }
end

etl.task :extract, 'billing_source', to: 'normalize' do |task|
  Billing.each_invoice { |inv| task.send(inv) }
end

etl.task :transform, 'normalize', to: 'load_warehouse' do |task|
  task.each_recv do |data|
    # Transparent message delegator exposes .from while delegating methods to data
    case data.from
    when 'crm_source'
      task.send({ type: :customer, payload: data.attributes })
    when 'billing_source'
      task.send({ type: :invoice, payload: data.attributes })
    end
  end
end

etl.task :load, 'load_warehouse' do |task|
  task.each_recv { |msg| Warehouse.ingest(msg) }
end

pipeline.run
```

### Scenario 3: Fan-out Conditional Routing and Broadcasting
```ruby
pipeline = Rettle.new
etl = pipeline
etl.task :extract, 'event_stream', to: 'route_events' do |task|
  Events.each { |e| task.send(e) }
end

etl.task :transform, 'route_events', to: ['audit_trail', 'db_sync'] do |task|
  task.each_recv do |event|
    if event[:severity] == :critical
      # Broadcast to both audit_trail and db_sync
      task.send(event)
    else
      # Route exclusively to db_sync
      task.send(event, to: 'db_sync')
    end
  end
end

etl.task :load, 'audit_trail', to: [] do |task|
  task.each_recv { |evt| SecurityLogger.log(evt) }
end

etl.task :load, 'db_sync' do |task|
  task.export(size: 500) { |batch| EventModel.insert_all(batch) }
end

pipeline.run
```

### Scenario 4: Horizontal Scaling via Task Worker Pools
```ruby
pipeline = Rettle.new
etl = pipeline
# Single extractor producing file paths (1:N)
etl.task :extract, 'list_files', to: 'parse_files' do |task|
  Dir.glob('/data/large_inputs/*.csv') { |path| task.send(path) }
end

# 8 competing workers parsing CSV files in parallel (N:M)
etl.task :transform, 'parse_files', workers: 8, to: 'heavy_computation' do |task|
  task.each_recv do |path|
    CSV.foreach(path, headers: true) { |row| task.send(row) }
  end
end

# Hardware-scaled workers running CPU transformations (M:1)
etl.task :transform, 'heavy_computation', workers: :cpu, to: 'bulk_writer' do |task|
  task.each_recv do |row|
    transformed = ComplexTransformer.compute(row)
    task.send(transformed)
  end
end

# Single load task aggregating all incoming items into database batches
etl.task :load, 'bulk_writer', workers: 1 do |task|
  task.export(size: 2000) { |batch| Record.insert_all(batch) }
end

pipeline.run
```

---

## 6. Scope Boundaries

### 6.1 In Scope
* Declarative pipeline syntax via `Rettle.new` and `etl.task`.
* Unified task declaration via `etl.task(type, name, to: ..., workers: ..., params: ...)`.
* Automatic sequential connection (auto-connect) based on declaration order when `to:` is omitted.
* Explicit topology wiring supporting single targets, fan-in multiplexing, and fan-out arrays.
* Ahead-of-time static DAG validation (cycle detection, unresolved target detection, reachability checks, duplicate detection).
* Task data flow through the `task` block parameter, with external-state safety managed by authors.
* Separation of definition time (Builder / Definition) and execution time (`Pipeline#run`).

### 6.2 Out of Scope
* Dynamic runtime graph mutation (altering DAG connections or injecting tasks during active data streaming).
* Graphical User Interfaces (GUI) for drag-and-drop pipeline construction.
* Distributed cross-machine clustering (DAG execution across multiple independent server nodes).
* Interactive step-by-step pipeline debugging or step-over execution controls.

---

## 7. Related Documents & Cross-References

* [Root PRD (docs/prd.md)](../prd.md) - Overall product vision, architectural pillars, and subsystem taxonomy.
* [Task Subsystem PRD (docs/task/prd.md)](../task/prd.md) - Abstract execution unit, worker pools, and task block interfaces.
* [Network Subsystem PRD (docs/network/prd.md)](../network/prd.md) - Channel wiring, bounded queues, multiplexing, and EOF coordination.
* [Message Subsystem PRD (docs/message/prd.md)](../message/prd.md) - Transparent envelope delegation, metadata exposure (`.from`), and lineage propagation.
