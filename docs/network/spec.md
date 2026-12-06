# Technical Specification - Rettle Network Subsystem

> **Worker dispatch update (2026-12-03):** The former shared-channel competing-consumer design described below is superseded. Network maintains a bounded input channel per worker and selects an available channel in round-robin order, skipping full channels; senders wait when all are full. This applies to queue and pipe. Capacity is `queue_size` channel units per worker; with batching, one unit is a batch, and dispatch selects a worker per batch. A producer's partial batch is flushed on successful completion. Workers drain accepted units before normal EOF; cancellation discards pending work. Selection does not guarantee equal item counts, worker affinity, or processing completion order. Task target selection and broadcast semantics are unchanged.


[日本語 (Japanese)](spec.ja.md) | [PRD](prd.md) | [ADR](adr.md)

* **Status**: Active (binary framing, JSON and batching implemented)
* **Last Updated**: 2026-12-01
* **Scope**: `Rettle::Network` (`lib/rettle/network.rb`) and task-boundary transport contracts (`Task#send`, `Task#each_recv`)

This specification bridges the architectural decisions in [ADR](adr.md) and the implementation. It defines the concrete transport behavior, serialization contracts, wire protocols, batching rules, and error semantics for the Rettle Network subsystem.

---

## Implementation update

`Pipeline#run(serializer: :marshal, batch_size: 1)` preserves the default behavior. Set `serializer: :json` and/or `batch_size: N` to opt in. JSON uses Ruby JSON conversion for payload and metadata, so types and hash keys may change. Provenance and timestamps are preserved. Each producer buffers independently per target; successful completion flushes remaining items. With the serializing options, snapshotting still occurs at each send, so batching reduces channel operations but does not eliminate per-item snapshot serialization. Pipe channels now use the binary framing described in section 4.2; section 4.1 is historical. MessagePack is not implemented.

## 1. Status Conventions

Each section distinguishes between:
* **Baseline**: Historical behavior before the optimization.
* **Target**: Optimization design; see the implementation update above for current availability.

---

## 2. Serialization Boundary & Snapshot Semantics

### 2.1 Data independence and shared references
* **Declarative Pipeline (`Task#send` / `Task#each_recv`)**:
  * With `:marshal` or `:json`, each item sent via `Task#send` is logically isolated from the sender at send time (snapshot semantics).
  * With those serializing options, mutating an object in the sender after `Task#send`, or mutating a received object in one downstream fan-out consumer, must not affect other tasks or consumers.
  * With `serializer: :none`, payloads and nested metadata are shared references; no snapshot or fan-out isolation is provided. This mode requires the current thread-based `:queue` transport and cannot be used with `:pipe`.
* **Direct Channel API (`Rettle::Network#write` / `#read`)**:
  * `:queue` passes object references directly when `Rettle::Network#write` is called outside `Task#send`.
  * `:pipe` always serializes and deserializes at the channel boundary.

### 2.2 Serializer selection and compatibility

Use `pipeline.run(serializer: :marshal)` (the default) or opt in with `pipeline.run(serializer: :json, batch_size: 100)`. `Rettle::TransportCodec` centralizes serializer validation and opt-in message encoding; the default unbatched Marshal path retains a direct fast path. Additional serializers can be implemented in the codec when needed. Unsupported names raise `ArgumentError`.

| Serializer | Payload and metadata compatibility |
| --- | --- |
| `:marshal` | Preserves the types of Marshal-compatible Ruby objects, including Symbols, Time and custom classes. Both sides need the class definitions. IO, Proc and other objects unsupported by Marshal cannot be sent. |
| `:none` | Passes references without serialization. Available only with `network: :queue`; mutations can be observed by the sender and other consumers. The caller must coordinate access. |
| `:json` | Uses Ruby JSON conversion. Hash keys become strings; symbols and other values may change type, custom objects may become strings, and unsupported values may fail. Choose it only when the application accepts those conversions. |

For example, `{ name: :alice }` is received as `{ "name" => "alice" }` with JSON. Message provenance (`from`, `origin`, `hops`) and message timestamps are encoded separately and retained; JSON conversion also applies to user metadata. These options affect declarative pipeline messages, not direct `Network` queue operations. With `:pipe`, the channel additionally uses Marshal for its outer frame, including when the message serializer is JSON.

---

## 3. Transport Specifications

### 3.1 Queue Transport (`type: :queue`) — Baseline
* **Primitive**: `Thread::SizedQueue.new(queue_size)` (default `QUEUE_SIZE = 256`).
* **Write (`write(data)`)**:
  * Rejects `nil` (`ArgumentError`).
  * Pushes `data` into the `SizedQueue`; blocks the calling thread when the queue holds `queue_size` items.
* **Read (`read`)**:
  * Raises `CancelledError` if `@cancelled` is `true` before or after `SizedQueue#pop`.
  * Returns `nil` once the queue is closed and drained.
* **Close**:
  * `close`: Calls `@channel.close` (allows buffered items to drain before returning `nil`).
  * `close_reader`: Sets `@cancelled = true`, calls `@channel.close` and `@channel.clear` to unblock readers immediately and discard buffered items.

### 3.2 Pipe Transport (`type: :pipe`) — Baseline
* **Primitive**: `IO.pipe` (`@channel[0]` read fd, `@channel[1]` write fd).
* **Concurrency**:
  * `read` is synchronized with `@read_lock` (`Mutex`).
  * `write` is synchronized with `@write_lock` (`Mutex`).
* **Backpressure**: Enforced by the OS kernel pipe buffer when the downstream reader lags.
* **Close**:
  * `close`: Closes `@channel[1]` (write fd) unless already closed.
  * `close_reader`: Sets `@cancelled = true` and closes `@channel[0]` (read fd) unless already closed.

---

## 4. Wire Protocol & Framing (`:pipe`)

### 4.1 Baseline: Length-Prefixed Hex-Encoded Marshal Framing
Historical format, superseded by section 4.2:

1. **Write Sequence**:
   * Serialize payload: `mdata = Marshal.dump(data).unpack("h*")[0]`
   * Write ASCII byte-length header followed by newline: `<mdata.size>\n`, flush write fd.
   * Write hex payload `mdata`, flush write fd.
2. **Read Sequence**:
   * Read header line via `fd.gets`. If `nil` (EOF): raise `CancelledError` if `@cancelled`, otherwise close read fd and return `nil`.
   * Validate header matches `/\A[0-9]+\n\z/`; otherwise raise `ProtocolError`.
   * Read exact `size` bytes via `fd.read(size)`. If `nil` or `payload.bytesize != size`, raise `ProtocolError`.
   * Validate hex payload matches `/\A(?:[0-9a-f]{2})+\z/`; otherwise raise `ProtocolError`.
   * Deserialize via `Marshal.load([payload].pack("h*"))`; rescue `StandardError` and raise `ProtocolError`.
3. **Protocol Error Handling**:
   * On `ProtocolError`, `close_reader` is invoked immediately before re-raising.

### 4.2 Target: Binary Length-Prefixed Framing
Implemented on `:pipe`:

1. **Wire Format**:
   * Replace ASCII decimal header + hex encoding with a fixed-width unsigned big-endian binary length prefix (e.g., 4-byte `uint32` via `[bytes.bytesize].pack("N")`) followed directly by the raw serialized bytes.
   * Eliminates `unpack("h*")` / `pack("h*")` CPU overhead and halves wire payload size.
2. **Read Sequence**:
   * Read exact 4-byte length header via `fd.read(4)`. On `nil` (EOF at frame boundary), handle normal EOF or `CancelledError`. On partial header (`bytesize < 4`), raise `ProtocolError`.
   * Unpack length `size = header.unpack1("N")`, then read exact `size` bytes via `fd.read(size)`.
   * Deserialize the outer channel unit using Marshal; raise `ProtocolError` on a truncated payload or deserialization failure. Pipeline snapshot bytes inside the unit are decoded using the selected message serializer.

---

## 5. Batching & Flush Contract — Target

Agreed optimization to amortize per-item serialization and channel synchronization overhead while preserving the `Task#send` / `Task#each_recv` 1-item-at-a-time API:

1. **Opt-In Configuration**:
   * Default behavior remains unbatched (`batch_size = 1` or disabled) to preserve synchronous behavior and existing test expectations.
   * Users opt in by specifying `batch_size: N` (`N > 1`) on pipeline execution.
2. **Buffering & Serialization**:
   * Outbound items are buffered per producer / target channel up to `batch_size`.
   * With `:marshal` or `:json`, each item is serialized at send time; `:none` buffers references instead. When the buffer reaches `batch_size`, the array of snapshots or references is written as a single channel unit (one `SizedQueue#push` or one `:pipe` frame).
   * On the receiving side, each snapshot is deserialized (or each reference passed through) and yielded item-by-item through `Task#each_recv`.
3. **Flush & Lifecycle Guarantees**:
   * **Normal Completion**: Any remaining buffered items (< `batch_size`) must be flushed before the producer releases its reference count and triggers channel `close`.
   * **Error / Abort**: On unhandled task exceptions, buffered items are discarded and `close_reader` cancels downstream consumers immediately.
   * **Fan-Out Independence**: Per-target buffers must remain isolated so targeted `task.send(data, to: ...)` routes only to the intended target.
   * **Backpressure Semantics**: On `:queue`, `queue_size` bounds the number of queued *batches per worker* (effective queued items scale with `queue_size * batch_size * workers`), which must be accounted for in memory budgeting.

---

### 5.1 Whole-batch serialization (opt-in)

`pipeline.run(batch_size: 100, batch_serialization: true, serializer: :marshal)` buffers messages per producer and target, serializes each full batch once, and decodes it once on receipt. `each_recv` still yields individual messages. A partial batch is serialized when its producer completes successfully. The default `batch_serialization: false` keeps send-time snapshots for Marshal and JSON.

With this option, a send buffers references until serialization; it does not snapshot at `send`. The caller must keep the payload and nested metadata unchanged until all relevant target batches have been serialized. There is no public per-batch flush acknowledgement, so keeping them unchanged until the producer finishes is the safe rule. Mutating them concurrently with serialization is unsafe. Marshal can preserve shared references within one batch: sending the same mutable object more than once may make the received items share it. Serialized fan-out batches are decoded independently. With `serializer: :none`, references remain shared after delivery as well; batching does not provide isolation. Pipe and queue support the serializing modes; `:none` remains queue-only.

---

### Explicit worker selection

A pipeline task can send to a specific zero-based worker with `task.send(data, to: :save, worker: 0)`. `worker: :same` selects the sender's `task.worker_index`. With `to:` omitted, the selected index applies to every declared target. Each target must have that index; invalid indexes raise `ArgumentError` before sending. A selected worker that has exited raises `ClosedChannelError`; a full selected worker waits for capacity without rerouting. Explicit selection does not advance the automatic round-robin cursor. The same index refers to a worker of each target task, not a pipeline-wide worker.

Batch buffers are separate for each producer, target and worker selection, including the automatic selection. A full or final partial batch is delivered to its selected worker; automatic batches are dispatched at flush. Separate buffers may flush in a different order from calls to `send`.

### Worker retirement

When a worker returns, Network removes its input from dispatch. If a channel unit remains assigned to that worker, the pipeline raises `ClosedChannelError` rather than silently discarding it. A unit already read by the worker, including any remaining items of a batch, is the worker's responsibility. If no workers remain, further sends fail. Cancellation wakes senders waiting for capacity.

---

## 6. Error Taxonomy — Baseline

* `ArgumentError`: Raised when `nil` is passed to `write` (`nil` is reserved for EOF) or an unsupported `type:` is passed to `Network.new`.
* `Rettle::Network::ClosedChannelError` (`< Rettle::Error`): Raised on `write` when the writer or reader end is closed (`Errno::EPIPE`, `IOError`, `ClosedQueueError`).
* `Rettle::Network::ProtocolError` (`< Rettle::Error`): Raised on `:pipe` when a frame header or payload is malformed, truncated, or fails deserialization. Triggers `close_reader`.
* `Rettle::Network::CancelledError` (`< Rettle::Error`): Raised on `read` when the channel has been cancelled via `close_reader`.

---

## 7. References

* [Network Subsystem PRD](prd.md)
* [Network Subsystem ADR](adr.md)
* [Message Subsystem PRD](../message/prd.md)
* [Task Subsystem ADR](../task/adr.md)
