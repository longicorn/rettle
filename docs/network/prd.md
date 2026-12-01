# Product Requirements Document (PRD) - Rettle Network Subsystem

[日本語 (Japanese)](prd.ja.md) | [Technical Spec](spec.md) | [ADR](adr.md)

## 1. Subsystem Overview & Vision

### 1.1 Overview
The Network subsystem (`Rettle::Network`) provides a unified, transport-agnostic communication and routing layer for the Rettle ETL framework. It abstracts data exchange between pipeline stages (`extract`, `transform`, `load`), enabling isolated tasks to stream data seamlessly across thread boundaries, process boundaries, or future network boundaries.

Under Rettle's declarative DSL architecture, the network subsystem decouples pipeline topology wiring (ahead-of-time DAG resolution, fan-in multiplexing, fan-out routing) and execution mechanics (task worker pools, competing consumers) from task-internal processing logic.

### 1.2 Architectural Vision
While Rettle's current baseline uses thread workers and supports in-memory queue and pipe channels, `Rettle::Network` is deliberately architected not to be restricted to local environments:
* **Decoupled Execution & Transport**: Tasks interact strictly through abstract communication endpoints (`send` and `each_recv`). Whether data travels through an in-memory queue, an IPC pipe, or a remote socket is fully transparent to user ETL code.
* **Serialization Boundary & Data Independence**: By default, declarative task sends (`task.send`) isolate payloads by serializing at the task boundary rather than sharing mutable object references. This snapshot semantics prevents post-send sender mutations or concurrent fan-out mutations from corrupting other tasks, and ensures user code behaves identically across `Thread`, `fork` (process), `:queue`, `:pipe`, and future remote-machine boundaries.
* **Declarative Topology Wiring**: Channels are instantiated and interconnected ahead of time during pipeline resolution, eliminating runtime wiring logic or mutable closure captures.
* **Transparent Message Wrapping**: Items traversing the network layer are automatically wrapped into `Rettle::Message` envelopes, preserving direct payload access while surfacing provenance metadata (e.g., `.from`, `.raw`).
* **Distributed Extensibility**: Future transport drivers (TCP sockets, Unix domain sockets) can be introduced to offload resource-intensive transformation or extraction stages across container or cluster nodes without altering task contracts.

---

## 2. Target Users & Scope

### 2.1 Target Users
* **Ruby & Rails Developers**: Implementing high-throughput ETL pipelines where tasks scale horizontally (`workers: N`) and communicate across thread/process boundaries without altering task definitions.
* **Systems Architects**: Designing streaming data ingestion workflows that require built-in backpressure, safe resource cleanup, and a path toward distributed remote node execution.

### 2.2 In Scope
* **Unified Transport Interface**: Standardized channel API (`read`, `write`, `close`, `close_reader`) backing `Task#send` and `Task#each_recv`.
* **Supported Transports**:
  * **Thread Transport (`:queue`)**: In-memory streaming backed by `Thread::SizedQueue` with bounded buffer capacity (default: 256) ; direct channel operations pass references, while declarative task sends snapshot messages.
  * **Pipe Transport (`:pipe`)**: `IO.pipe` with length-prefixed, hex-encoded `Marshal` framing. Current workers remain threads; process workers are not implemented.
* **Ahead-of-Time Channel Wiring & Multi-Target Topology**:
  * **Fan-In (Multiplexing)**: Multiple upstream tasks or worker threads write into a shared inbound downstream channel.
  * **Fan-Out (Targeted Routing & Broadcasting)**: Tasks connected to multiple downstream targets route messages conditionally via `task.send(data, to: 'target')` or broadcast to all downstream targets via `task.send(data)`.
  * **Sequential Auto-Connect**: Automatic channel wiring in definition order when explicit `to:` targets are omitted.
* **Transparent Message Wrapping (`Rettle::Message`)**:
  * Transparent delegation to application payloads via `SimpleDelegator` (e.g., `data[:field]`, `data.id`).
  * Explicit provenance and metadata exposure (`data.from` identifying the sending task name, `data.raw` providing the underlying payload).
* **Worker Pools & Competing Consumers**:
  * Channel sharing across multiple worker threads belonging to the same task definition (`workers: N`).
  * Workers pull concurrently from the task's shared inbound channel (work-stealing) with automatic load balancing.
* **Coordinated EOF & Lifecycle Management**:
  * Reference-counted upstream producer tracking for fan-in and worker pools.
  * Stream EOF (`nil`) is delivered to downstream consumers only when *all* upstream producers connected to that channel have completed successfully. If any upstream producer fails or aborts, EOF is withheld and downstream channels are cancelled.
  * Clean wake-up and teardown for all competing consumer threads upon channel closure or cancellation.
* **Backpressure & Resource Safety**:
  * Strict channel bounds preventing unbounded buffer growth.
  * Deterministic descriptor and queue closure preventing deadlocks and memory leaks.
* **Channel Contract & Error Handling**:
  * Rejection of `nil` writes (reserved for EOF).
  * Separation of writer closure (`close`) and reader cancellation (`close_reader`).
  * Explicit reader cancellation semantics: readers on cancelled channels are unblocked and aborted rather than receiving normal EOF (`nil`), preventing downstream tasks from executing post-stream actions on partial streams.
  * Explicit error classes: `Rettle::Network::ClosedChannelError` and `Rettle::Network::ProtocolError`.

### 2.3 Out of Scope (Current Baseline)
* External message brokers (e.g., Apache Kafka, RabbitMQ).
* Distributed consensus protocols (e.g., Raft, Paxos).
* Dynamic service discovery and mesh networking.

---

## 3. Core Solutions & Feature Map

| Capability | Solution Feature | Target Environment | Priority |
| :--- | :--- | :--- | :--- |
| **In-Memory Streaming** | `SizedQueue` channel with bounded capacity (256) | Multi-threaded local tasks | High (Baseline) |
| **Pipe Streaming** | `IO.pipe` channel with length-prefixed hex Marshal payload | Thread workers | High (Baseline) |
| **Ahead-of-Time Wiring** | Graph-level channel instantiation based on `to:` declarations | All environments | High (Baseline) |
| **Fan-In Multiplexing** | Shared inbound channel receiving from multiple upstream producers | Multi-producer topologies | High (Baseline) |
| **Fan-Out Routing** | Conditional routing (`to:`) and full downstream broadcasting | Multi-consumer topologies | High (Baseline) |
| **Message Encapsulation** | `Rettle::Message` transparent wrapper with `.from` and `.raw` | All channel transmissions | High (Baseline) |
| **Worker Pool Balancing** | Shared inbound channel with competing consumer work-stealing | High-throughput tasks (`workers: N`) | High (Baseline) |
| **Coordinated EOF** | Producer reference counting ensuring EOF only after all writers finish | Multiplexed / Pooled channels | High (Baseline) |
| **Backpressure Control** | Bounded channel buffers suspending upstream writes when full | High-volume streaming | High (Baseline) |
| **Channel Contracts & Errors** | `ClosedChannelError`, `ProtocolError`, reader cancellation | Robust stream supervision | High (Baseline) |
| **Remote Socket Transport** | TCP/TLS socket transport for distributed task execution | Multi-node / Cloud instances | Medium (Roadmap) |
| **Direct Binary Framing** | Big-endian binary length prefixing eliminating hex conversion | High-throughput optimization | Medium (Roadmap) |

---

## 4. Architecture & Technical Design

### 4.1 Channel Abstraction & Topology Model

Tasks in Rettle never communicate directly; all data exchange is mediated by `Rettle::Network` channel instances configured ahead of time by the DAG compiler:

```mermaid
flowchart TD
    subgraph Upstream ["Upstream Tasks"]
        U1["Extract Task 1<br/>task.send(data)"]
        U2["Extract Task 2<br/>task.send(data, to: 'transform')"]
    end

    subgraph NetworkLayer ["Rettle::Network Channel & Routing Layer"]
        direction TB
        Router["Ahead-of-Time Channel Router<br/>(Fan-In Multiplexer / Fan-Out Dispatcher)"]
        MsgWrap["Message Envelope<br/>Rettle::Message.new(data, from: task_name)"]

        subgraph ChannelInstance ["Task Inbound Channel (:queue or :pipe)"]
            Buf["Bounded Buffer / Pipe (Capacity: 256)"]
            Coord["Producer Ref-Counter / EOF Coordinator"]
        end

        Router --> MsgWrap
        MsgWrap --> Buf
        Coord -.->|Closes upon all producers finished| Buf
    end

    subgraph Downstream ["Downstream Task Worker Pool ('transform', workers: 3)"]
        direction TB
        W1["Worker 1 (each_recv)"]
        W2["Worker 2 (each_recv)"]
        W3["Worker 3 (each_recv)"]
    end

    U1 --> Router
    U2 --> Router
    Buf -->|Competing Consumers / Work-Stealing| W1
    Buf -->|Competing Consumers / Work-Stealing| W2
    Buf -->|Competing Consumers / Work-Stealing| W3
```

### 4.2 Supported Transports

#### 1. Queue Transport (`type: :queue`)
* **Underlying Primitive**: `Thread::SizedQueue.new(256)`.
* **Behavior**:
  * `write(data)`: Pushes directly into the queue. Suspends calling thread if buffer capacity (256 items) is reached until downstream consumers pop items.
  * `read`: Pops from the queue. Suspends calling thread until an item arrives or the queue is closed.
  * `close`: Calls `SizedQueue#close`. Drains remaining queued items; subsequent reads return `nil`, signaling EOF to consumers.
  * `close_reader`: Unblocks pending readers and drains queue resources upon early task termination.

#### 2. Pipe Transport (`type: :pipe`)
* **Underlying Primitive**: `IO.pipe` (unidirectional anonymous Unix pipe).
* **Behavior**:
  * Serializes and frames each message over the byte stream so arbitrary payloads traverse stream boundaries cleanly without delimiter collisions.
  * **EOF Handling**: Returns `nil` when the reader observes EOF after writer file descriptor closure.
  * **Reader Cancellation**: `close_reader` closes the read descriptor immediately.
  * Concrete wire framing and serializer formats are specified in [Technical Spec](spec.md#4-wire-protocol--framing-pipe).

### 4.3 Multi-Target Routing & Multiplexing Mechanics

1. **Ahead-of-Time Channel Wiring**:
   * During pipeline execution preparation (`run`), each task definition's inbound channel is instantiated.
   * Outbound routing tables are built from `to:` declarations:
     * **Sequential Connection**: If `to:` is omitted, the task's outbound target is set to the subsequent task in definition order.
     * **Explicit Target**: `to: 'task_name'` binds the outbound target to the specified task's inbound channel.
     * **Fan-Out**: `to: ['target_a', 'target_b']` registers multiple outbound channels.
2. **Fan-In (Multiplexing)**:
   * When multiple upstream tasks (or multiple upstream worker threads) target the same downstream task, all writers hold references to the target task's inbound channel.
   * The network channel coordinates thread-safe concurrent writes.
3. **Fan-Out (Targeted Routing & Broadcasting)**:
   * When a task calls `task.send(data, to: 'target_a')`, the network layer looks up `'target_a'` in the task's outbound channel map and writes only to that channel.
   * When a task calls `task.send(data)` without a target, the network layer broadcasts the message to *all* registered downstream channels.

### 4.4 Transparent Message Encapsulation (`Rettle::Message`)

> [!NOTE]
> Detailed requirements, multi-hop lifecycle rules, and architectural decisions are consolidated in [Message Subsystem PRD (`docs/message/prd.md`)](../message/prd.md) and [Message Subsystem ADR (`docs/message/adr.md`)](../message/adr.md).

To provide provenance and routing metadata without forcing task logic to manually unwrap payloads:
* **Automatic Wrapping**: During transmission (`Task#send`), the network layer encapsulates the raw payload into a `Rettle::Message` object before pushing into the channel:
  ```ruby
  message = Rettle::Message.new(payload, from: task.name)
  ```
* **Transparent Delegation**: `Rettle::Message` inherits from `SimpleDelegator` (or delegates method calls directly to `payload`), allowing downstream receivers to interact with the message as if it were the raw object:
  ```ruby
  task.each_recv do |data|
    # Transparent access to payload methods
    record_id = data[:id]

    # Metadata inspection
    source_task = data.from
    raw_payload = data.raw
  end
  ```
* **Integrity Across Serialization**: For `:pipe` transports, `Rettle::Message` objects are fully serialized and reconstituted with `.from` and metadata intact across process boundaries.

### 4.5 Task Worker Pools & Competing Consumers

1. **Shared Inbound Channel**:
   * For tasks configured with `workers: N` (or `workers: :cpu`), all $N$ worker threads share the single inbound `Rettle::Network` channel assigned to that task.
2. **Competing Consumers (Work-Stealing)**:
   * Workers execute identical task execution blocks and concurrently invoke `read` on the shared channel via `task.each_recv`.
   * The underlying transport (`Thread::SizedQueue` or synchronized pipe reader) guarantees that each message is consumed by exactly one available worker, naturally balancing workload without centralized dispatching.
3. **Multi-Worker Topologies**:
   * Seamlessly supports `1:N` distribution (single extractor feeding a pool of transformers), `N:M` processing (parallel transformers feeding parallel aggregators), and `N:1` collection (parallel transformers feeding a single database loader).

### 4.6 Lifecycle Management & Coordinated EOF Termination

In multiplexed (Fan-In) and multi-worker pipelines, closing a channel prematurely when one producer finishes would starve remaining producers and crash downstream workers:
1. **Producer Reference Counting**:
   * Each inbound channel maintains an active producer reference count initialized to the number of upstream writer tasks/workers connected to it.
2. **Coordinated Channel Closure**:
   * As each upstream task/worker completes its execution block successfully, it notifies the downstream channel of writer completion.
   * The downstream channel decrements its active producer counter.
   * Only when the active producer counter reaches zero without failure does the channel execute its actual writer `close`.
   * If any upstream producer fails or encounters an unhandled exception, normal channel closure is aborted. EOF is not delivered; instead, downstream channels are cancelled.
3. **Competing Consumer Termination vs. Abort**:
   * For `:queue` transports, successful `SizedQueue#close` causes waiting worker threads in the pool to receive `nil` once queued items are drained, allowing all $N$ worker threads to exit cleanly upon normal EOF.
   * For `:pipe` transports, closing the write file descriptor upon successful completion delivers `EOFError` to readers once buffered bytes are consumed, signaling `nil` (EOF) to consumers.
   * Upon cancellation (`close_reader`), waiting and subsequent reader operations are aborted immediately, preventing consumers from treating truncated input as successful completion.

### 4.7 Channel Contract, Validation & Error Handling

* **Nil Rejection**: Passing `nil` to `write` raises `ArgumentError`. `nil` is strictly reserved as the internal stream termination (EOF) sentinel.
* **Writer Closure vs. Reader Cancellation**:
  * `close`: Closes the transmission end upon successful upstream completion. Buffered messages remain readable until the buffer is exhausted, after which readers receive `nil` (EOF).
  * `close_reader`: Closes the receiving end immediately, terminating active readers and discarding remaining buffered data (used for fail-fast error aborts or task timeouts). Readers unblocked by cancellation do not receive `nil` as a successful EOF.
* **Error Classes**:
  * `Rettle::Network::ClosedChannelError`: Raised when attempting to write to a channel whose writer or reader is closed.
  * `Rettle::Network::ProtocolError`: Raised when receiving malformed, incomplete, or corrupted frames over stream transports (`:pipe`). Reading is aborted and the reader descriptor is closed immediately.

---

## 5. Non-Functional Requirements

### 5.1 Performance & Latency
* **Serialization-Preserving Optimization**: Direct `Network` queue operations pass object references, whereas declarative `task.send` normally enforces serialization at the task boundary to preserve data independence and portability across threads, processes (`fork`), and remote hosts. For workloads that explicitly accept shared mutable data, `serializer: :none` passes references on thread-based queues only; `:pipe` rejects it. Other options include opt-in JSON, batching, and binary stream framing (see [Technical Spec](spec.md)).
* **Efficient Stream I/O**: The `:pipe` transport must flush headers promptly to prevent reader latency without introducing excessive small-packet fragmentation.

### 5.2 Memory Safety & Backpressure
* **Bounded Buffer Limits**: Channels must enforce strict capacity limits (default `QUEUE_SIZE = 256`), preventing upstream producers from saturating process memory when downstream consumers are slow.
* **Kernel Pipe Backpressure**: For `:pipe`, operating system pipe buffer limits naturally suspend upstream write calls until the downstream OS process consumes data.

### 5.3 Concurrency & Thread-Safety
* **Multiplexing Integrity**: Multiple concurrent threads writing to a shared inbound queue or reading from a shared consumer queue must not suffer race conditions or corrupted message boundaries.
* **Deterministic EOF Synchronization**: Atomic reference counting must ensure downstream channels never close prematurely during fan-in or multi-worker execution, and withhold EOF upon failure.

### 5.4 Fault Tolerance & Cleanup
* **Fail-Fast Teardown**: Upon an unhandled task exception, the supervisor invokes `close_reader` across all active task channels, withholding normal EOF, unblocking waiting workers with an abort signal, and releasing file descriptors immediately without hanging processes, leaving orphaned threads, or permitting downstream post-processing on partial data.

---

## 6. Future Extensibility & Distributed Roadmap

1. **TCP / TLS Socket Transport (`:tcp`)**:
   * Enables downstream tasks to run on separate hosts, worker containers, or edge nodes.
   * Senders connect via TCP sockets; receiver tasks bind listening servers.
2. **Unix Domain Socket Transport (`:unix`)**:
   * Provides high-performance IPC between independent processes on the same host without requiring a shared process parent hierarchy.
3. **Direct Binary Length-Prefix Framing**:
   * Replaces hexadecimal conversion (`pack("h*")` / `unpack("h*")`) with direct fixed-width big-endian binary length headers.
   * Halves payload byte volume on the wire and eliminates hex encoding CPU overhead in high-throughput pipelines.
4. **Opt-In Fast Serializers & Batching**:
   * Allows workloads with compatible data types to opt into faster serializers (`JSON`, `MessagePack`) and `batch_size` buffering while keeping `Task#send` / `Task#each_recv` item-level APIs and data-independence guarantees intact (see [Technical Spec](spec.md)).
