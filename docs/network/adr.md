# Architecture Decision Records (ADR) - Rettle Network Subsystem

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](adr.ja.md) | [PRD](prd.md) | [Technical Spec](spec.md)

* **Status**: Accepted
* **Date**: 2026-11-21 (Updated: 2026-12-01)
* **Deciders**: Rettle Core Contributors
* **Consulted**: `docs/network/prd.md`, `docs/network/spec.md`, `docs/adr.md`, `docs/task/adr.md`, `lib/rettle/network.rb`

This document records the architectural and design decisions established for the `Rettle::Network` communication subsystem within the Rettle ETL framework.

---

## Decision Summary

| Decision Area | Chosen Approach | Primary Rationale |
| :--- | :--- | :--- |
| **Channel Abstraction** | Transport-Agnostic Unified Channel (`read`, `write`, `close`, `close_reader`) | Decouples ETL task logic from underlying concurrency primitives (threads, pipes, sockets). |
| **Transport Strategy** | Dual Transport: Bounded In-Memory Queue (`:queue`) and IPC Pipe (`:pipe`) | Provides an in-memory channel and a framed pipe transport; declarative sends snapshot messages. |
| **Wire Protocol** | Binary Length-Prefixed Marshal Serialization | Delimits stream messages cleanly over byte streams (`IO.pipe`) without framing collisions. |
| **Lifecycle & EOF** | Coordinated EOF via Upstream Producer Reference Counting | Ensures channels remain open during fan-in and multi-worker execution until all writers complete successfully, withholding EOF upon failure. |
| **Validation & Errors** | Rejection of `nil` Writes, Dedicated `ClosedChannelError` & `ProtocolError` | Preserves `nil` strictly for EOF; isolates broken pipes and malformed framing safely. |
| **Cancellation** | Explicit Reader Cancellation (`close_reader`) vs. Writer Closure (`close`) | Allows draining buffered items on normal termination while unblocking readers immediately with an abort signal on failure. |
| **Topology & Wiring** | Ahead-of-Time DAG Channel Wiring, Auto-Connect, and Multi-Target Routing | Resolves topology statically from `to:` declarations; supports fan-in multiplexing and fan-out dispatch. |
| **Message Encapsulation** | Transparent `Rettle::Message` Envelope via `SimpleDelegator` | Preserves direct payload method access while providing source provenance (`.from`) and metadata (`.raw`). |
| **Worker Pools** | Shared Inbound Channels with Competing Consumers (Work-Stealing) | Dynamically balances workloads across worker pools (`workers: N`) with coordinated EOF teardown. |
| **Serialization & Optimization** | Default Serialization + Opt-In Shared References, Fast Serializers, Batching & Binary Framing | Preserves data independence across `Thread`/`fork`/remote boundaries while enabling high-throughput optimization. |

---

## ADR-NET-001: Transport-Agnostic Channel Abstraction

### Status
Accepted

### Context
ETL pipeline tasks (`extract`, `transform`, `load`) need to stream data across various execution boundaries—such as threads within a single Ruby process, separate child processes, or potentially distributed remote nodes. If task implementations were tightly coupled to specific concurrency primitives (e.g., directly calling `Thread::Queue#push` or reading from file descriptors), swapping concurrency models or introducing remote worker capabilities would require extensive refactoring of user-facing task definitions and pipeline orchestration logic.

### Decision
* Encapsulate all low-level transmission, buffering, and serialization logic inside the `Rettle::Network` class.
* Expose a uniform, synchronous channel interface:
  * `read`: Consumes and returns the next object from the channel, returning `nil` on stream closure/EOF.
  * `write(data)`: Serializes (if required) and transmits data into the channel, blocking if buffer capacity is saturated.
  * `close`: Closes the transmission end of the channel, signaling completion to downstream consumers.
  * `close_reader`: Closes the receiving end of the channel, unblocking pending readers during early cancellation.
* Tasks interact with the network exclusively through `Task#send` (which calls `Network#write`) and `Task#each_recv` (which iterates over `Network#read` until `nil`).

### Consequences
* **Positive**:
  * Complete decoupling of ETL business logic from data transport mechanisms.
  * Pipeline concurrency mode can be switched between threads, processes, or future network sockets by simply specifying the transport type on initialization.
  * Simplified unit testing using mock transports.
* **Negative**:
  * Minor indirection overhead compared to direct in-memory variable passing.

---

## ADR-NET-002: Dual Concurrency Transport Strategy (`:queue` and `:pipe`)

### Status
Accepted

### Context
Rettle currently runs workers as threads and supports queue and pipe channels. Process and Ractor workers, including their interaction with Network and the safety of forking a multithreaded host, require separate design.

Queue and pipe are transport choices; selecting a pipe does not start a process.

### Decision
* Provide two first-class transport implementations selectable via `type`:
  1. **Queue Transport (`type: :queue`)**:
     * Backed by `Thread::SizedQueue.new(256)`.
     * Direct channel operations pass references in memory; declarative task sends snapshot messages before delivery.
     * Enforces backpressure by suspending the calling thread when the queue reaches 256 items.
  2. **Pipe Transport (`type: :pipe`)**:
     * Backed by `IO.pipe` (anonymous unidirectional Unix pipe).
     * Uses framed serialization between the current thread workers; it does not create processes.
     * Enforces OS-level backpressure through kernel pipe buffer blocking when the downstream reader is slow.

### Consequences
* **Positive**:
  * Bounded in-memory queues support thread-based pipelines; message snapshots add serialization overhead.
  * A framed byte-stream transport that can be used by thread workers.
  * Consistent backpressure behavior across both concurrency modes, strictly preventing out-of-memory errors.
* **Negative**:
  * Declarative pipeline message payloads must be `Marshal`-serializable for both transports: `task.send` snapshots messages before queue delivery, while pipe framing serializes them. Direct queue operations on `Network` still pass references.

---

## ADR-NET-003: Length-Prefixed Hex-Encoded Marshal Wire Protocol

Superseded by binary framing in ADR-NET-010 and the technical specification.

### Status
Accepted

### Context
When streaming arbitrary Ruby objects over stream-oriented transports (such as `IO.pipe` or future TCP sockets), the transport operates on a continuous stream of bytes without inherent message boundaries. The protocol must:
1. Reliably delineate distinct message frames without risking data loss or packet fragmentation.
2. Safely serialize complex Ruby objects (hashes, custom models, arrays) without delimiter collision.
3. Handle graceful termination when the writer closes the stream.

### Decision
* Adopt an explicit length-prefixed framing protocol with hexadecimal-encoded `Marshal` serialization for stream transports:
  1. **Serialization**: Convert object to bytes using `Marshal.dump(data)`, then encode as hex string using `.unpack("h*")[0]`.
  2. **Framing Header**: Transmit the payload byte length as an ASCII integer string followed by a newline delimiter (`\n`).
  3. **Payload Transmission**: Transmit the exact hex payload string.
  4. **Reading**: Read the length header via `IO#readline`, read exactly `size` bytes via `IO#read(size)`, decode hex using `[mstr].pack("h*")`, and deserialize via `Marshal.load`.
  5. **Termination**: Return `nil` when `IO#readline` raises `EOFError`.

### Consequences
* **Positive**:
  * Completely immune to payload delimiter collisions.
  * Stream reading is robust against partial reads and fragmentation.
  * Hex representation simplifies stream inspection and debugging.
* **Negative**:
  * Hex encoding doubles payload size on the wire and adds conversion CPU cycles.
  * Architectural roadmap transitions to raw binary length prefixing and pluggable serializers without changing the channel boundary contract (see `ADR-NET-010` and [Technical Spec](spec.md)).

---

## ADR-NET-004: Coordinated Lifecycle Management, EOF Propagation, and Producer Reference Counting

### Status
Accepted (Updated to supersede single-writer restriction)

### Context
In streaming ETL pipelines, downstream tasks must terminate cleanly when upstream stages complete processing. Lingering worker threads or processes holding open file descriptors can cause deadlocks, resource exhaustion, or hanging pipelines.
Conversely, if an upstream stage fails or aborts prematurely, downstream tasks must not observe a normal EOF marker (`nil`), which would cause them to mistakenly proceed to post-stream actions (e.g. deletion sweeps) on truncated input.

Previously, Rettle enforced a strict Single Input Principle (one writer per channel) because multiple independent writers closing the same channel could trigger premature downstream EOF. With the adoption of ahead-of-time DAG resolution, fan-in multiplexing (ADR-005), and task worker pools (ADR-007), multiple upstream tasks and concurrent worker threads now frequently write into a single shared inbound channel.

### Decision
* Implement **Producer Reference Counting** for all channels receiving data from multiple upstream producers or worker threads:
  1. **Reference Tracking**:
     * Each downstream inbound channel tracks the number of active upstream producers connected to it.
     * The count is initialized during pipeline resolution to the total number of connected upstream tasks (and their respective worker threads).
  2. **Coordinated Closure vs. Abort**:
     * When an upstream task or worker completes its execution block successfully, it calls `close_producer` (or notifies completion to the channel).
     * The channel decrements its active producer counter.
     * The physical writer endpoint (`SizedQueue#close` or `@fds[1].close`) is executed **only when the active producer count reaches zero without error**.
     * If any contributing upstream producer fails or encounters an unhandled exception, normal channel closure is aborted. Normal EOF is withheld, and downstream channels are cancelled.
  3. **Consumer Drainage & Termination vs. Abort**:
     * Closing `:queue` upon successful completion unblocks all waiting consumer threads, which drain buffered items and receive `nil` (EOF).
     * Closing `:pipe` write descriptor upon successful completion delivers `EOFError` to readers once all buffered bytes are consumed, returning `nil`.
     * Downstream `Task#each_recv` iterators exit naturally upon receiving `nil` only after successful upstream completion.
     * Upon cancellation (`close_reader`), waiting readers are unblocked with an abort signal rather than a normal EOF, ensuring `Task#each_recv` does not exit cleanly into post-stream logic.

### Consequences
* **Positive**:
  * Safely enables fan-in multiplexing and worker pool scaling without premature channel closure or data loss.
  * Prevents partial-stream data from being interpreted as normal EOF by downstream tasks, eliminating risks of partial processing or erroneous post-stream cleanup.
  * Prevents pipeline hangs, orphaned threads, and leaked file descriptors.
  * No sentinel tokens (e.g., `:eof`) required in application data payloads.
* **Negative**:
  * The channel layer must track producer registration and handle thread-safe atomic decrement operations.

---

## ADR-NET-005: Channel Validation and Stream Error Taxonomy

### Status
Accepted

### Context
Channels must handle edge cases—such as attempts to write `nil`, broken pipes, and stream corruption—deterministically and safely across both thread and process transports.

### Decision
* **Reject `nil` Writes**: Passing `nil` to `Network#write` raises `ArgumentError`. `nil` is strictly reserved as the internal stream termination (EOF) sentinel.
* **Transport Whitelist**: Only `:queue` and `:pipe` are valid transport types during initialization.
* **Stream Error Classification**:
  * Raise `Rettle::Network::ClosedChannelError` when attempting to write to a channel whose writer or reader has closed (e.g., broken pipe `EPIPE` or closed queue).
  * Raise `Rettle::Network::ProtocolError` when encountering invalid framing headers, truncated payloads, or deserialization failures over stream transports (`:pipe`).
* **Error Teardown**: Upon a `ProtocolError`, the channel closes the reader file descriptor immediately to halt corrupted stream consumption.

### Consequences
* **Positive**:
  * Consistent error contracts across in-memory queues and IPC pipes.
  * Unambiguous EOF signaling.
  * Fail-fast detection of framing corruption and broken pipe boundaries.
* **Negative**:
  * Applications cannot transmit literal `nil` payloads across channels (applications should wrap optional values in structures or hashes).

---

## ADR-NET-006: Reader Cancellation and Closed Writes

### Status
Accepted

### Context
During pipeline error handling or task aborts (e.g., when an upstream worker encounters an exception), waiting consumer threads or reader processes must be unblocked immediately without waiting for upstream producers to finish writing, and without mistaking the unblock for a normal EOF (`nil`). Conversely, normal completion requires allowing downstream consumers to drain buffered items.

### Decision
* Separate writer completion from reader cancellation:
  1. `close`: Closes the transmission end of the channel upon successful completion. Buffered items remain available for reading until fully drained, after which `nil` is delivered.
  2. `close_reader`: Closes the receiving end immediately:
     * For `:pipe`, closes the read descriptor (`@fds[0]`), causing pending or subsequent `IO#read` operations to abort immediately.
     * For `:queue`, closes and unblocks waiting readers with an abort signal rather than delivering a normal EOF (`nil`).
     * Readers unblocked by cancellation do not return `nil` to `Task#each_recv`, preventing the loop from exiting cleanly into subsequent post-stream actions.
  3. Writes attempted after either `close` or `close_reader` raise `Rettle::Network::ClosedChannelError`.

### Consequences
* **Positive**:
  * Clean separation between normal EOF drainage and fail-fast task cancellation.
  * Enables the pipeline supervisor to unblock all consumer threads instantly upon fatal errors.
  * Eliminates the risk of consumers misinterpreting cancellation as normal stream exhaustion.
* **Negative**:
  * Senders writing into a cancelled channel must expect `ClosedChannelError`.

---

## ADR-NET-007: Ahead-of-Time DAG Channel Wiring and Multiplexed Routing (Fan-In and Fan-Out)

### Status
Accepted

### Context
ETL pipelines require flexible topologies, including sequential pipelines, multi-producer aggregation (fan-in), and multi-consumer distribution (fan-out). In earlier designs, channel connections were dynamically established via imperative runtime calls, which prevented static validation and coupled tasks to pipeline wiring.

### Decision
* **Ahead-of-Time Channel Resolution**:
  * During pipeline execution preparation (`run`), each task definition's inbound channel is instantiated.
  * Outbound routing tables are constructed declaratively from `to:` declarations:
    * **Sequential Auto-Connect**: When `to:` is omitted, the task automatically connects to the next task in definition order (`task_1 -> task_2 -> ... -> task_n`), regardless of task types.
    * **Explicit Target**: `to: 'task_name'` binds outbound writes directly to the destination task's inbound channel.
    * **Fan-Out**: `to: ['target_a', 'target_b']` binds multiple outbound channels to the sending task.
* **Fan-In (Multiplexing)**:
  * Multiple upstream tasks targeting the same downstream task share references to the destination's inbound channel.
  * The channel safely synchronizes concurrent writes and coordinates EOF via producer reference counting (ADR-NET-004).
* **Fan-Out (Targeted Routing & Broadcasting)**:
  * Calling `task.send(data, to: 'target_a')` routes the message specifically to the `'target_a'` inbound channel.
  * Calling `task.send(data)` without a target broadcasts the item to all connected downstream channels.

### Consequences
* **Positive**:
  * Clean declarative pipeline topology without runtime wiring boilerplate.
  * Cycle detection, unreachable node checks, and channel pre-allocation happen before tasks run.
  * High routing flexibility supporting both targeted dispatch and stream broadcasting.
* **Negative**:
  * Dynamic topology reconfiguration during execution is not supported.

---

## ADR-NET-008: Transparent Message Wrapping (`Rettle::Message`) via Delegation

### Status
Accepted

> [!NOTE]
> Detailed architectural decisions regarding the `Rettle::Message` envelope, multi-hop lineage, lifecycle propagation, collision resolution, and IPC serialization are consolidated in [Message Subsystem ADR (`docs/message/adr.md`)](../message/adr.md).

### Context
In multiplexed fan-in or complex branching pipelines, downstream tasks frequently need to determine which upstream stage generated a given data record. Requiring developers to manually bundle metadata into custom hashes or envelopes creates boilerplate, breaks downstream method access expectations, and complicates payload processing.

### Decision
* Encapsulate every item traversing the network layer inside a `Rettle::Message` envelope:
  1. **Automatic Ingestion Wrapping**:
     * When `task.send(data)` is invoked, `Rettle::Network` wraps the payload into `Rettle::Message.new(data, from: task.name)` before writing to the channel.
  2. **Transparent Delegation (`SimpleDelegator`)**:
     * `Rettle::Message` inherits from Ruby's `SimpleDelegator` (or delegates all unknown methods to `@payload`).
     * Downstream tasks in `task.each_recv do |data|` access domain methods and keys directly (e.g., `data[:id]`, `data.name`).
  3. **Provenance & Metadata Inspection**:
     * `data.from`: Returns the name of the upstream task that sent the message.
     * `data.raw`: Returns the unwrapped underlying payload object.
  4. **Serialization Preservation**:
     * For `:pipe` transports, `Rettle::Message` serializes cleanly via `Marshal`, preserving `.from` provenance across process boundaries.

### Consequences
* **Positive**:
  * Transparent origin tracking across complex DAG topologies without manual wrapping boilerplate.
  * Backwards-compatible with existing downstream code expecting direct payload access.
* **Negative**:
  * Minor memory allocation overhead per message wrapper.
  * Payload methods named `from` or `raw` will be shadowed by the wrapper (accessible via `data.raw.from` if necessary).

---

## ADR-NET-009: Competing Consumers on Shared Channels for Task Worker Pools

### Status
Accepted

### Context
ETL pipelines frequently encounter performance bottlenecks in CPU-heavy transformations or rate-limited I/O operations. Scaling such stages previously required manually declaring duplicate tasks and implementing custom dispatching logic.

### Decision
* Implement **Competing Consumers (Work-Stealing)** on shared `Rettle::Network` channels for tasks configured with `workers: N` (or `workers: :cpu`):
  1. **Shared Inbound Channel**:
     * All N worker threads belonging to a task definition share a single inbound `Rettle::Network` channel.
  2. **Work-Stealing Distribution**:
     * Workers concurrently invoke `read` on the shared channel via `task.each_recv`.
     * The underlying synchronization (`SizedQueue` mutexes or synchronized pipe reads) ensures that each message is consumed by exactly one available worker.
     * Workloads automatically balance dynamically across workers according to individual item processing durations.
  3. **Topology Agnosticism**:
     * Seamlessly supports `1:N` distribution, `N:M` processing, and `N:1` aggregation.
     * Upstream senders simply call `task.send(data)` without knowing downstream worker counts.
  4. **Coordinated Worker Teardown**:
     * Closing the inbound channel (after all upstream producers complete) unblocks all N competing worker threads with `nil`, ensuring all workers terminate cleanly once buffered items are drained.

### Consequences
* **Positive**:
  * Effortless horizontal scaling for bottleneck stages via a single configuration parameter (`workers:`).
  * Dynamic, optimal load balancing without central scheduler contention.
  * Unifies 1:N dispatching, N:M processing, and N:1 collection under a single channel primitive.
* **Negative**:
  * Processing order across parallel workers is non-deterministic.
  * Future process-based worker pools and descriptor ownership require separate design.

---

## ADR-NET-010: Serialization Boundary, Data Independence, and Serialization-Preserving Optimization

### Status
Accepted

### Context
High-volume ETL workloads incur measurable CPU and synchronization overhead from per-message `Marshal` snapshots and hex-encoded `:pipe` framing. A common optimization idea is to bypass serialization on in-memory `:queue` channels (`no_marshal` / reference passing). However, Rettle's architecture is designed to scale across multiple execution boundaries:
1. **Thread workers** (`:queue` and `:pipe` today).
2. **Process workers (`fork`)** and isolated IPC (`:pipe`, `:unix`).
3. **Distributed / remote machines** (`:tcp` in the roadmap).

If `:queue` bypassed serialization via shared object references, mutations after `task.send` or concurrent mutations across fan-out consumers would corrupt state, and user tasks would silently break when moving from `Thread` to `fork` or remote machines.

### Decision
* **Default Serialization Boundary and Explicit Shared References**:
  * Data independence (snapshot semantics at send time) is the default contract of `Task#send`, regardless of whether the underlying transport is `:queue`, `:pipe`, or a remote socket.
  * Concrete serializer choices (`Marshal`, `JSON`, `MessagePack`) are implementation details behind this boundary, not the boundary itself.
* **Optimize Throughput**:
  * `serializer: :none` explicitly opts into shared references on thread-based `:queue`; `:pipe` rejects it. Senders and consumers must coordinate mutations, and fan-out consumers share the payload.
  1. **Serializer Selection**: Keep `Marshal` as the default for Ruby type preservation; offer `JSON` explicitly for compatible payloads. `Rettle::TransportCodec` owns selection and message encoding. Document conversion behavior so users can choose; add other serializers when needed. Pipe channel framing currently uses Marshal independently of this selection.
  2. **Opt-In Batching (`batch_size`)**: `batch_serialization: true` additionally defers serialization to batch flush; callers must keep buffered data unchanged until serialization completes. The default retains per-send snapshots.
     **Batching**: Buffer and serialize multiple items per channel operation while keeping the 1-item `Task#send` / `Task#each_recv` API and unbatched default for synchronous/test compatibility.
  3. **Binary Length-Prefixed Framing on `:pipe`**: Eliminate hex encoding in favor of raw binary framing to remove conversion CPU cost and halve wire size.
* **Separate Rationale from Wire Details**:
  * Concrete wire formats, serializer contracts, and flush rules are maintained in [Technical Spec](spec.md).

### Consequences
* **Positive**:
  * Preserves data isolation by default; shared-reference mode explicitly gives up isolation and portability.
  * Enables substantial throughput improvements while keeping `Task#send` / `Task#each_recv` contracts intact.
* **Negative**:
  * Opt-in fast serializers narrow supported Ruby types compared to `Marshal`.
  * Opt-in batching increases buffered memory per channel (`queue_size * batch_size`) and requires deterministic flushing on normal task completion.

---

## References

* **Subsystem PRD**: [docs/network/prd.md](prd.md)
* **Subsystem Technical Spec**: [docs/network/spec.md](spec.md)
* **Task Subsystem ADR**: [docs/task/adr.md](../task/adr.md)
* **Framework Architecture Decisions**: [docs/adr.md](../adr.md) (ADR-002, ADR-005, ADR-006, ADR-007)
* **Implementation**:
  * `lib/rettle/network.rb`
  * `lib/rettle/message.rb`
