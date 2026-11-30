# Product Requirements Document (PRD) - Rettle Message Subsystem

[日本語 (Japanese)](prd.ja.md)

## 1. Subsystem Overview & Vision

### 1.1 Overview
The Message subsystem (`Rettle::Message`) provides a transparent, metadata-rich envelope abstraction for all data items flowing through Rettle ETL pipelines. In streaming pipelines spanning diverse topologies—including linear chains, fan-in multiplexers, fan-out routers, and multi-worker pools—downstream tasks require rich operational context (such as the sending task's identity, original source, timestamps, and tracing headers) without sacrificing the natural ergonomics of accessing domain payload attributes.

`Rettle::Message` solves this dual requirement by inheriting from Ruby's standard `SimpleDelegator`. It wraps domain payloads transparently, forwarding arbitrary method calls directly to the underlying object while exposing structured provenance and metadata accessors (`.from`, `.origin`, `.raw`, `.hops`, `.timestamp`, `.metadata`).

### 1.2 Purpose & Architectural Vision
Prior to this formalization, message handling and wrapping concepts were distributed across the **Task Subsystem** (`docs/task/`) and the **Network Subsystem** (`docs/network/`). This document consolidates, centralizes, and deepens those requirements into a single, cohesive specification.

The architectural principles guiding `Rettle::Message` are:
* **Zero Boilerplate Delegation**: Developers write standard Ruby domain transformations without unwrapping envelopes (e.g., `data[:id]`, `data.price`, `data.each`).
* **Deterministic Provenance Tracking**: Tasks in multiplexed fan-in stages inspect `data.from` to know which upstream task produced an item, applying source-specific transformation logic cleanly.
* **Lineage & Multi-Hop Auditability**: Pipelines track the path an item traverses (`origin`, `hops`), supporting comprehensive auditing, latency profiling, and debugging across complex DAGs.
* **Payload Disambiguation & Escape**: When underlying payloads have conflicting attributes (e.g., a database column named `from`), `data.raw` allows immediate, unambiguous access to the raw payload.
* **Transport & Serialization Agnosticism**: Messages are first-class, lightweight objects that serialize cleanly across thread queues (`:queue`), inter-process pipes (`:pipe`), and future distributed network transports without state corruption.

---

## 2. Target Users & Scope

### 2.1 Target Users
* **Pipeline Developers**: Authors of ETL tasks who need to inspect where data originated in fan-in topologies without having to alter the structure of raw input payloads.
* **Framework Engineers**: Maintainers of Rettle's network and task layers who rely on standardized message lifecycle guarantees across concurrent execution backends.
* **Data Engineers & Auditors**: Teams requiring end-to-end trace headers and lineage records across streaming stages.

### 2.2 In Scope
* **Transparent Delegation Model**: Seamless method and index forwarding to wrapped objects via `SimpleDelegator` (e.g., `[]`, `[]=`, method calls, Enumerable operations).
* **Provenance & Metadata Attributes**:
  * `from`: Name of the immediate upstream task that transmitted the message.
  * `origin`: Name of the initial producer task that introduced the data into the pipeline.
  * `hops`: Array of task names recording the transit history of the message.
  * `timestamp`: Creation time of the message (`Time.now`).
  * `metadata`: Extensible key-value store for correlation IDs, routing tags, and stage metrics.
  * `raw`: Direct accessor returning the unwrapped underlying payload (`__getobj__`).
* **Automated Ingestion & Forwarding Lifecycle**:
  * Automatic wrapping of raw objects into `Rettle::Message` within `Task#send` / `Network` channels.
  * Re-wrapping and lineage-updating semantics when intermediate tasks forward existing `Rettle::Message` instances.
* **Method Collision Handling**:
  * Deterministic shadowing resolution for payload attributes named `from`, `raw`, `origin`, etc., providing safe access via `data.raw.<method>` or `data.raw[:<key>]`.
* **Transport Serialization**:
  * Declarative task sends snapshot messages for each target; both queue and pipe payloads must be Marshal-compatible. This does not isolate external state captured by task blocks.
  * Complete compatibility with Ruby's `Marshal` for IPC stream framing over `IO.pipe`.
  * Deep immutability or shareability readiness for multi-process and multi-threaded runners.

### 2.3 Out of Scope
* Automatic schema enforcement or serialization formats beyond Ruby `Marshal` (e.g., Protocol Buffers, Avro, JSON Schema validation), which belong in user-defined task logic or dedicated validator middlewares.
* Integration with external message broker envelope standards (e.g., Kafka record headers or AMQP properties), which can be translated at extractor/loader task boundaries.

---

## 3. Core Solutions & Feature Map

| Capability | Solution Feature | Target Environment | Priority |
| :--- | :--- | :--- | :--- |
| **Transparent Delegation** | `SimpleDelegator` method forwarding to payload | Multi-threaded / Local / IPC | High (Baseline) |
| **Immediate Provenance** | `message.from` returning immediate sender task | Fan-in multiplexing topologies | High (Baseline) |
| **Payload Disambiguation** | `message.raw` exposing raw payload directly | Payloads with conflicting keys | High (Baseline) |
| **Original Origin Tracking** | `message.origin` preserving initial producer task | Multi-hop linear & branching DAGs | High (Baseline) |
| **Hop Lineage Audit** | `message.hops` recording ordered path of traversed tasks | Diagnostic & audit pipelines | High (Baseline) |
| **Extensible Metadata** | `message.metadata` (Hash) for custom headers/tags | Tracing & conditional routing | High (Baseline) |
| **Automatic Ingestion** | `Task#send` wraps raw data if not already wrapped | All task definitions | High (Baseline) |
| **Multi-Hop Preservation** | Preserves `origin`, `timestamp`, `metadata` while updating `from` & `hops` | Intermediate transform tasks | High (Baseline) |
| **Pipe Serialization** | Fully `Marshal`-serializable for `:pipe` transports | Current thread workers | High (Baseline) |

---

## 4. Architecture & Technical Design

### 4.1 Transparent Delegation Pattern

`Rettle::Message` subclasses `SimpleDelegator`, wrapping arbitrary Ruby objects (such as `Hash`, `Array`, `Struct`, or custom domain objects):

```ruby
module Rettle
  class Message < SimpleDelegator
    attr_reader :from, :origin, :hops, :timestamp, :metadata

    def initialize(payload, from:, origin: nil, hops: [], timestamp: nil, metadata: {})
      super(payload)
      @from = from.to_s
      @origin = (origin || from).to_s
      @hops = hops.empty? ? [@origin] : hops.dup
      @timestamp = timestamp || Time.now
      @metadata = metadata.dup
    end

    def raw
      __getobj__
    end
  end
end
```

Because `SimpleDelegator` forwards all unresolved method calls to `@payload` (`__getobj__`), downstream consumers use the message identically to the raw object:
* `message[:key]` invokes `@payload[:key]`
* `message.user_id` invokes `@payload.user_id`
* `message.each { |item| ... }` delegates iterating over collection payloads

```mermaid
flowchart LR
    Consumer["Task Block<br/>task.each_recv do |data|"]

    subgraph MessageWrapper ["Rettle::Message (SimpleDelegator)"]
        direction TB
        Accessors["Metadata Accessors<br/>.from, .origin, .hops, .timestamp, .metadata, .raw"]
        DelegatorCore["Delegation Engine<br/>__getobj__ / method_missing"]
    end

    subgraph Payload ["Raw Domain Object"]
        RawData["Hash / Struct / Model<br/>e.g., { id: 101, name: 'Alice', from: 'Tokyo' }"]
    end

    Consumer -->|data.from| Accessors
    Consumer -->|data.raw| Accessors
    Consumer -->|data[:id] / data.name| DelegatorCore
    DelegatorCore -->|forward calls| RawData
```

### 4.2 Metadata Model & Attributes

1. **`from` (`String`)**:
   - The immediate sending task name.
   - Updated each time a message is emitted by a task stage.
2. **`origin` (`String`)**:
   - The root producer task name that originally generated the item (e.g., `:extract_orders`).
   - Remains constant throughout the entire lifecycle of the message as it flows downstream.
3. **`hops` (`Array<String>`)**:
   - An ordered array of task names that have processed and forwarded this message (e.g., `["extract", "normalize", "enrich"]`).
   - Appended to by each intermediate task upon forwarding.
4. **`timestamp` (`Time`)**:
   - The wall-clock timestamp recorded at the moment of message creation at the pipeline origin.
   - Enables end-to-end latency calculations at terminal loader tasks (`Time.now - data.timestamp`).
5. **`metadata` (`Hash`)**:
   - An open key-value store for arbitrary application headers (e.g., correlation IDs, partition keys, schema versions, or routing flags).
6. **`raw` (`Object`)**:
   - Returns the underlying object without wrapper delegation.

### 4.3 Envelope Lifecycle & State Transitions

The lifecycle of a message spans generation, multi-hop transformation, and terminal consumption:

```mermaid
sequenceDiagram
    autonumber
    participant E as Extract Task ("extract_a")
    participant C1 as Network Channel 1
    participant T as Transform Task ("normalize")
    participant C2 as Network Channel 2
    participant L as Load Task ("load_db")

    Note over E: Produces raw payload { id: 42 }
    E->>C1: task.send({ id: 42 })
    Note over C1: Auto-wrapped into Rettle::Message<br/>from: "extract_a", origin: "extract_a", hops: ["extract_a"]

    C1->>T: task.each_recv do |data|
    Note over T: data.from == "extract_a"<br/>data[:id] == 42

    Note over T: Modifies payload or forwards
    T->>C2: task.send(data)
    Note over C2: Re-wrapped / Forwarded<br/>from: "normalize", origin: "extract_a", hops: ["extract_a", "normalize"]

    C2->>L: task.each_recv do |data|
    Note over L: Persists data.raw to DB<br/>Audit log latency: Time.now - data.timestamp
```

#### Lifecycle Rules:
1. **Creation (Source Tasks)**:
   - When `task.send(payload)` is called with an object that is *not* a `Rettle::Message`, the system instantiates:
     `Rettle::Message.new(payload, from: task.name, origin: task.name, hops: [task.name.to_s])`.
2. **Forwarding (Intermediate Tasks)**:
   - When `task.send(message)` is called with an *existing* `Rettle::Message`:
     - If the payload is modified or unchanged, `Task#send` creates a new `Rettle::Message` preserving `@origin`, `@timestamp`, and `@metadata`, while updating `@from = task.name.to_s` and appending `task.name.to_s` to `@hops`.
   - If an intermediate task creates an entirely new payload object `new_data` and wishes to forward provenance, it can supply explicit options: `task.send(new_data, origin: data.origin, metadata: data.metadata)`.
3. **Consumption (Terminal Tasks)**:
   - Loaders receive `Rettle::Message`.
   - For database bulk insertions or batch exporters, calling `data.raw` extracts clean, unadorned domain objects for batch operations without leaking wrapper instances.

### 4.4 Method Shadowing & Collision Resolution

Because `Rettle::Message` defines explicit accessor methods (`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`), a collision occurs if the underlying payload object also defines an accessor with the same name (for example, a database record with a `from` column, or a hash `{ from: "sender@example.com", raw: true }`).

To ensure total determinism:
* **Precedence Rule**: Accessor methods defined on `Rettle::Message` take absolute precedence when called directly on the message instance.
  * `data.from` always returns the sending task name (`String`).
  * `data.raw` always returns the wrapped payload.
* **Safe Attribute Escape**:
  * For Hash-like payloads: `data[:from]` accesses the underlying payload's key, because `[]` is delegated directly to `@payload`.
  * For Object-like payloads: `data.raw.from` invokes the underlying payload's `.from` method.
  * In all cases, `data.raw` provides a guaranteed, direct handle to bypass the delegator.

### 4.5 IPC & Serialization Safety

For the `:pipe` transport, including the current thread-based pipeline:
* `Rettle::Message` instances are serialized via `Marshal.dump` and framed over Unix pipes.
* The standard `SimpleDelegator` serializes cleanly with `Marshal` in Ruby, including instance variables `@from`, `@origin`, `@hops`, `@timestamp`, and `@metadata`.
* Upon deserialization at the receiving process, the reconstructed `Rettle::Message` maintains complete fidelity of both the wrapped payload and metadata without loss of class structure or method delegation.

---

## 5. Detailed System Requirements

### 5.1 Functional Requirements

* **MR-1 (Delegation & Duck Typing)**:
  * `Rettle::Message` must subclass `SimpleDelegator` and forward all undefined method calls to the underlying payload object.
  * It must correctly respond to `respond_to?` for any method implemented by the wrapped object.
* **MR-2 (Provenance Accessors)**:
  * Must provide readable attributes: `from` (`String`), `origin` (`String`), `hops` (`Array<String>`), `timestamp` (`Time`), and `metadata` (`Hash`).
* **MR-3 (Unwrapped Payload Extraction)**:
  * Must provide a `raw` method (and alias `__getobj__`) that returns the original wrapped payload.
* **MR-4 (Automatic Ingestion Wrapping)**:
  * `Task#send` must automatically encapsulate outgoing raw payloads into a `Rettle::Message` labeled with `from: task.name` before delivering them to downstream channels.
* **MR-5 (Multi-Hop Lineage Preservation)**:
  * When forwarding an existing `Rettle::Message` through `Task#send`, the message must preserve original `origin`, `timestamp`, and `metadata`, update `from` to the current task name, and append the current task name to `hops`.
* **MR-6 (Metadata Extensibility)**:
  * Must allow attaching custom metadata attributes (e.g., `task.send(data, metadata: { trace_id: "xyz" })`).
* **MR-7 (Collision Determinism)**:
  * Message wrapper methods (`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`) must not be overridden by payload attributes of the same name; access to conflicting payload attributes must be fully preserved via `data[:key]` or `data.raw.<method>`.
* **MR-8 (Serialization Compatibility)**:
  * Must support round-trip serialization and deserialization via `Marshal` across process pipes without loss of metadata or delegation capability.

### 5.2 Non-Functional Requirements

* **NFR-1 (Minimal Allocation Overhead)**:
  * Wrapper allocation must introduce negligible CPU and memory overhead compared to the streaming payload processing itself.
* **NFR-2 (Thread & Concurrency Safety)**:
  * Message instances passed through shared channel buffers (such as in `workers: N` worker pools) must be safe for concurrent consumption across multiple worker threads.
* **NFR-3 (Process Boundary Safety)**:
  * Deserialization over `:pipe` must recreate independent object graphs in receiving child processes, preventing cross-process reference leaks.

---

## 6. Interface Specification & Usage Examples

### 6.1 Class Definition

```ruby
# lib/rettle/message.rb
require 'delegate'

module Rettle
  class Message < SimpleDelegator
    attr_reader :from, :origin, :hops, :timestamp, :metadata

    def initialize(payload, from:, origin: nil, hops: nil, timestamp: nil, metadata: nil)
      super(payload)
      @from = from.to_s
      @origin = (origin || from).to_s
      @hops = hops ? hops.map(&:to_s) : [@origin]
      @timestamp = timestamp || Time.now
      @metadata = metadata ? metadata.dup : {}
    end

    def raw
      __getobj__
    end

    def inspect
      "#<Rettle::Message from=#{@from.inspect} origin=#{@origin.inspect} hops=#{@hops.inspect} payload=#{raw.inspect}>"
    end
  end
end
```

### 6.2 Primary Usage Scenarios

#### Scenario 1: Fan-In Provenance Routing
```ruby
etl = Rettle.new
etl.task :extract, 'orders_us', to: 'normalize' do |task|
  task.send({ order_id: 101, amount: 50.0 })
end

etl.task :extract, 'orders_eu', to: 'normalize' do |task|
  task.send({ order_id: 202, amount: 45.0 })
end

etl.task :transform, 'normalize', to: 'load_db' do |task|
  task.each_recv do |data|
    # Transparent payload access
    id = data[:order_id]

    # Source-dependent transformation using .from
    currency = case data.from
               when 'orders_us' then 'USD'
               when 'orders_eu' then 'EUR'
               end

    task.send(data.merge(currency: currency))
  end
end

etl.task :load, 'load_db' do |task|
  task.each_recv do |data|
    # Access raw payload for database insertion
    Database.insert(data.raw)
  end
end
```

#### Scenario 2: Collision Handling
```ruby
# Payload containing a conflicting 'from' field
raw_record = { from: "sender@example.com", subject: "Invoice", body: "..." }

task.each_recv do |data|
  # data.from returns the Rettle upstream task name (e.g., 'email_extractor')
  puts "Sent by task: #{data.from}"

  # data[:from] or data.raw[:from] returns payload value
  puts "Email from: #{data[:from]}"
  puts "Original payload: #{data.raw.inspect}"
end
```

#### Scenario 3: End-to-End Latency & Lineage Auditing
```ruby
task :load, 'audit_sink' do |task|
  task.each_recv do |data|
    latency_ms = (Time.now - data.timestamp) * 1000.0
    puts "[AUDIT] Record #{data[:id]} traversed #{data.hops.join(' -> ')} in #{latency_ms.round(2)}ms"
  end
end
```

---

## 7. Consolidation & Cross-Subsystem References

This document unifies and standardizes the requirements previously outlined in:
* **Core PRD**: [docs/prd.md](../prd.md) (Section 5, `Rettle::Message` domain model).
* **Task Subsystem PRD**: [docs/task/prd.md](../task/prd.md) (Section 4.2, FR-4 regarding transparent message reception in `Task#each_recv`).
* **Task Subsystem ADR**: [docs/task/adr.md](../task/adr.md) (Section 3.6, share-nothing parameter passing and isolated emission).
* **Network Subsystem PRD**: [docs/network/prd.md](../network/prd.md) (Section 4.4, transparent message encapsulation and automatic wrapping).
* **Network Subsystem ADR**: [docs/network/adr.md](../network/adr.md) (ADR-NET-008, transparent message wrapping via delegation).
