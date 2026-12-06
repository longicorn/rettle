# Product Requirements Document (PRD) - Rettle Network Subsystem

[日本語 (Japanese)](prd.ja.md) | [Technical Spec](spec.md) | [ADR](adr.md)

## 1. Subsystem Overview & Vision

### 1.1 Overview
The Network subsystem (`Rettle::Network`) provides a unified, transport-agnostic communication and routing layer for the Rettle ETL framework. It abstracts data exchange between pipeline stages (`extract`, `transform`, `load`), enabling isolated tasks to stream data seamlessly across thread boundaries, process boundaries, or future network boundaries.

Under Rettle's declarative DSL architecture, the network subsystem decouples pipeline topology wiring (ahead-of-time DAG resolution, fan-in multiplexing, fan-out routing) and execution mechanics (task worker pools, per-worker round-robin dispatch) from task-internal processing logic.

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
  * **Pipe Transport (`:pipe`)**: `IO.pipe` with binary length-prefixed `Marshal` framing. Current workers remain threads; process workers are not implemented.
* **Ahead-of-Time Channel Wiring & Multi-Target Topology**:
  * **Fan-In (Multiplexing)**: Multiple upstream tasks or worker threads write into a shared inbound downstream channel.
  * **Fan-Out (Targeted Routing & Broadcasting)**: Tasks connected to multiple downstream targets route messages conditionally via `task.send(data, to: 'target')` or broadcast to all downstream targets via `task.send(data)`.
  * **Sequential Auto-Connect**: Automatic channel wiring in definition order when explicit `to:` targets are omitted.
* **Transparent Message Wrapping (`Rettle::Message`)**:
  * Transparent delegation to application payloads via `SimpleDelegator` (e.g., `data[:field]`, `data.id`).
  * Explicit provenance and metadata exposure (`data.from` identifying the sending task name, `data.raw` providing the underlying payload).
* **Worker Pools & Per-Worker Round-Robin Dispatch**:
  * Bounded input channel per worker (`queue` or `pipe`, capacity `queue_size` channel units per worker) for tasks configured with `workers: N`.
  * Round-robin available-channel dispatch skipping full channels; senders wait when all are full.
* **Coordinated EOF & Lifecycle Management**:
  * Reference-counted upstream producer tracking for fan-in and worker pools.
  * Stream EOF (`nil`) is delivered to downstream consumers only when *all* upstream producers connected to that channel have completed successfully. If any upstream producer fails or aborts, EOF is withheld and downstream channels are cancelled.
  * Workers drain accepted units before normal EOF; cancellation discards pending work and wakes waiting senders and readers cleanly.
* **Backpressure & Resource Safety**:
  * Strict channel bounds preventing unbounded buffer growth.
  * Deterministic descriptor and queue closure preventing deadlocks and memory leaks.
* **Channel Contract & Error Handling**:
  * Rejection of `nil` writes (reserved for EOF).
  * Separation of writer closure (`close`) and reader cancellation (`close_reader`).
  * Explicit reader cancellation semantics: readers on cancelled channels are unblocked and aborted rather than receiving normal EOF (`nil`), preventing downstream tasks from executing post-stream actions on partial streams.
  * Explicit error classes: `Rettle::Network::ClosedChannelError` and `Rettle::Network::ProtocolError`.

### 2.3 Out of Scope
* External message brokers (e.g., Apache Kafka, RabbitMQ).
* Distributed consensus protocols (e.g., Raft, Paxos).
* Dynamic service discovery and mesh networking.

---

## 3. Core Solutions & Feature Map

| Capability | Solution Feature | Target Environment | Priority |
| :--- | :--- | :--- | :--- |
| **In-Memory Streaming** | `SizedQueue` channel with bounded capacity (256) | Multi-threaded local tasks | High |
| **Pipe Streaming** | `IO.pipe` channel with binary length-prefixed Marshal framing | Thread workers | High |
| **Ahead-of-Time Wiring** | Graph-level channel instantiation based on `to:` declarations | All environments | High |
| **Fan-In Multiplexing** | Shared inbound routing receiving from multiple upstream producers | Multi-producer topologies | High |
| **Fan-Out Routing** | Conditional routing (`to:`) and full downstream broadcasting | Multi-consumer topologies | High |
| **Message Encapsulation** | `Rettle::Message` transparent wrapper with `.from` and `.raw` | All channel transmissions | High |
| **Worker Pool Dispatch** | Per-worker bounded input channels with round-robin available-channel dispatch | High-throughput tasks (`workers: N`) | High |
| **Coordinated EOF** | Producer reference counting ensuring EOF only after all writers finish | Multiplexed / Pooled channels | High |
| **Backpressure Control** | Bounded channel buffers suspending upstream writes when full | High-volume streaming | High |
| **Channel Contracts & Errors** | `ClosedChannelError`, `ProtocolError`, reader cancellation | Robust stream supervision | High |
| **Batching & Fast Serializers** | Opt-in `batch_size`, `batch_serialization`, and `JSON` serializer | High-throughput pipelines | Medium |
| **Remote Socket Transport** | TCP/TLS socket transport for distributed task execution | Multi-node / Cloud instances | Medium (Roadmap) |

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
        Router["Ahead-of-Time Channel Router<br/>(Fan-In / Fan-Out & Round-Robin Worker Dispatch)"]
        MsgWrap["Message Envelope<br/>Rettle::Message.new(data, from: task_name)"]

        subgraph WorkerChannels ["Per-Worker Bounded Channels (:queue or :pipe, Capacity: queue_size)"]
            Buf1["Worker 1 Channel"]
            Buf2["Worker 2 Channel"]
            Buf3["Worker 3 Channel"]
            Coord["Producer Ref-Counter / EOF Coordinator"]
        end

        Router --> MsgWrap
        MsgWrap -->|Round-Robin Available| Buf1
        MsgWrap -->|Round-Robin Available| Buf2
        MsgWrap -->|Round-Robin Available| Buf3
        Coord -.->|Closes upon all producers finished| WorkerChannels
    end

    subgraph Downstream ["Downstream Task Worker Pool ('transform', workers: 3)"]
        direction TB
        W1["Worker 1 (each_recv)"]
        W2["Worker 2 (each_recv)"]
        W3["Worker 3 (each_recv)"]
    end

    U1 --> Router
    U2 --> Router
    Buf1 --> W1
    Buf2 --> W2
    Buf3 --> W3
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

### 4.5 Task Worker Pools & Per-Worker Round-Robin Dispatch

1. **Per-Worker Bounded Input Channels**:
   * For tasks configured with `workers: N` (or `workers: :cpu`), Network maintains a bounded input channel (`queue` or `pipe`) per worker, with capacity `queue_size` channel units per worker (with batching, one unit is a batch).
2. **Round-Robin Available-Channel Dispatch**:
   * Dispatch selects an available worker channel in round-robin order, skipping full channels; senders wait when all channels are full.
   * With batching, dispatch selects a worker per batch, and a producer's partial batch is flushed on successful completion.
   * Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection (`to:`) and broadcast semantics remain unchanged.
3. **Multi-Worker Topologies**:
   * Supports `1:N` distribution (single extractor feeding a pool of transformers), `N:M` processing (parallel transformers feeding parallel aggregators), and `N:1` collection (parallel transformers feeding a single database loader).

### 4.6 Lifecycle Management & Coordinated EOF Termination

In multiplexed (Fan-In) and multi-worker pipelines, closing a channel prematurely when one producer finishes would starve remaining producers and crash downstream workers:
1. **Producer Reference Counting**:
   * Each inbound channel maintains an active producer reference count initialized to the number of upstream writer tasks/workers connected to it.
2. **Coordinated Channel Closure**:
   * As each upstream task/worker completes its execution block successfully, it notifies the downstream channel of writer completion.
   * The downstream channel decrements its active producer counter.
   * Only when the active producer counter reaches zero without failure does the channel execute its actual writer `close`.
   * If any upstream producer fails or encounters an unhandled exception, normal channel closure is aborted. EOF is not delivered; instead, downstream channels are cancelled.
3. **Worker Termination vs. Abort**:
   * For `:queue` transports, successful `SizedQueue#close` causes each worker thread in the pool to drain accepted units before receiving `nil` (normal EOF) and exiting cleanly.
   * For `:pipe` transports, closing the write file descriptor upon successful completion delivers `EOFError` to readers once buffered bytes are consumed, signaling `nil` (EOF) to consumers.
   * Upon cancellation (`close_reader`), pending work is discarded and waiting/subsequent reader operations are aborted immediately, preventing consumers from treating truncated input as successful completion.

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
* **Multiplexing Integrity**: Multiple concurrent threads writing to per-worker bounded channels must not suffer race conditions or corrupted message boundaries.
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
3. **Additional Serializers (e.g., `MessagePack`)**:
   * Extends `Rettle::TransportCodec` with additional compact binary serializers beyond `Marshal` and `JSON` when needed (see [Technical Spec](spec.md)).
