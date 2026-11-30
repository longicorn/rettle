# Architecture Decision Records (ADR) - Rettle Message Subsystem

[日本語 (Japanese)](adr.ja.md)

* **Status**: Accepted
* **Date**: 2026-11-30
* **Deciders**: Rettle Core Contributors
* **Consulted**: `docs/message/prd.md`, `docs/adr.md`, `docs/task/adr.md`, `docs/network/adr.md`, `lib/rettle/network.rb`, `lib/rettle/task.rb`

This document records the architectural and design decisions established for the `Rettle::Message` envelope and data encapsulation subsystem within the Rettle ETL framework.

Prior to this document, message handling specifications were dispersed between the Task subsystem (`docs/task/`) and Network subsystem (`docs/network/`). This document consolidates, centralizes, and solidifies those architectural decisions into a dedicated specification.

---

## Decision Summary

| Decision Area | Chosen Approach | Primary Rationale |
| :--- | :--- | :--- |
| **Delegation Pattern** | Transparent Envelope via `SimpleDelegator` | Preserves direct payload ergonomics (`data[:key]`, `data.method`) while attaching metadata without unwrapping boilerplate. |
| **Provenance & Lineage** | Multi-Hop Lineage Tracking (`from`, `origin`, `hops`, `timestamp`) | Provides immediate sender routing for fan-in while preserving original source, end-to-end latency, and an immutable audit trail. |
| **Ingestion & Lifecycle** | Automated Ingestion & Lineage Propagation in `Task#send` | Shields user task code from envelope mechanics; automatically wraps raw payloads and updates hops/from during intermediate forwarding. |
| **Collision Resolution** | Wrapper Accessor Precedence with `data.raw` Escape Hatch | Guarantees deterministic framework behavior when payloads contain conflicting attributes (e.g., `from`); enables raw data extraction. |
| **Serialization & IPC** | Native `Marshal` Serialization for `:pipe` Transports | Preserves delegation and metadata in framed serialization; process workers require future design. |

---

## ADR-MSG-001: Transparent Message Envelope via `SimpleDelegator`

### Status
Accepted

### Context
In streaming ETL pipelines spanning arbitrary DAG topologies (linear chains, fan-in multiplexers, fan-out routers, and worker pools), downstream tasks require rich execution context—such as the identity of the emitting task, provenance history, and timestamps.

Three architectural alternatives were evaluated for packaging data with its metadata:

1. **Option A: Explicit Container Envelope (`Message = Struct.new(:data, :from, :metadata)`)**:
   - Requires consumers to unpack payloads explicitly in every task block (e.g., `task.each_recv { |msg| record = msg.data; id = record[:id] }`).
   - Introduces severe boilerplate across pipeline steps and breaks backward compatibility with existing tasks that expect raw objects.
2. **Option B: In-Place Mutation of Payload (injecting `_from` or `_meta` into the payload Hash)**:
   - Pollutes domain payloads with internal framework metadata.
   - Fails completely for non-Hash payloads (e.g., domain structs, ActiveRecord models, arrays, primitives) and creates risks of key collisions.
3. **Option C: Transparent Wrapper via `SimpleDelegator` (Chosen)**:
   - Subclasses Ruby's standard `SimpleDelegator`, transparently proxying all method and index calls to the underlying payload while exposing framework metadata accessors (`.from`, `.origin`, `.hops`, `.timestamp`, `.metadata`, `.raw`).

### Decision
Adopt **Option C: Transparent Wrapper via `SimpleDelegator`**:
* Define `Rettle::Message < SimpleDelegator`.
* The wrapper delegates all method calls, indexing (`[]`, `[]=`), and enumerable behaviors to the underlying payload object via `__getobj__`.
* Consumers interact with messages identically to the wrapped domain objects without manual unwrapping boilerplate.

```ruby
task.each_recv do |data|
  # Direct payload access (forwarded to payload via SimpleDelegator)
  record_id = data[:id]
  total     = data.calculate_total

  # Transparent metadata access
  sender_task = data.from
  raw_payload = data.raw
end
```

### Consequences
* **Positive**:
  * Zero-boilerplate access to domain payload data.
  * Drop-in compatibility for tasks expecting domain objects.
  * Universal support for arbitrary payload types (Hashes, Structs, custom classes).
* **Negative**:
  * Slight indirection overhead due to method proxying through `SimpleDelegator`.
  * Method collisions require a clear precedence rule (resolved in ADR-MSG-004).

---

## ADR-MSG-002: Multi-Hop Provenance & Lineage Tracking (`from`, `origin`, `hops`, `timestamp`)

### Status
Accepted

### Context
In complex ETL DAGs, tracking only the immediate upstream task (`from`) is insufficient:
1. **Fan-In Routing**: Needs `from` to know which immediate task sent the record.
2. **End-to-End Latency**: Terminal loader tasks need to know when data entered the pipeline (`timestamp`) to measure end-to-end processing latency (`Time.now - data.timestamp`).
3. **Root Source Differentiation**: Multi-stage pipelines (e.g., `extract_orders -> filter -> enrich -> load`) need to identify the original producer (`origin = "extract_orders"`) even after traversing intermediate transformation tasks.
4. **Auditability & Observability**: Diagnostic tools and error logs need the complete transit path (`hops = ["extract_orders", "filter", "enrich"]`) to trace pipeline bottlenecks and transformation history.

### Decision
Incorporate a structured metadata model into `Rettle::Message`:
* **`from` (`String`)**: The immediate upstream task name that emitted the item. Updated at each forwarding stage.
* **`origin` (`String`)**: The initial producer task name where the item entered the pipeline. Remains immutable across forwarding stages.
* **`hops` (`Array<String>`)**: Ordered sequence of task names that have processed and forwarded this message.
* **`timestamp` (`Time`)**: The wall-clock time (`Time.now`) recorded at initial message creation. Remains unchanged across forwarding stages.
* **`metadata` (`Hash`)**: Extensible dictionary for application headers (trace IDs, partition keys, schema versions).
* **`raw` (`Object`)**: Direct accessor returning the unwrapped underlying payload (`__getobj__`).

### Consequences
* **Positive**:
  * Unambiguous provenance inspection for both immediate multiplexing and long-range DAG auditing.
  * Built-in end-to-end latency measurement without third-party APM dependencies.
  * Immutable historical trail (`origin`, `hops`, `timestamp`) preserved across stages.
* **Negative**:
  * Small additional memory footprint per message for storing strings and arrays.

---

## ADR-MSG-003: Automated Ingestion & Lineage Propagation in `Task#send`

### Status
Accepted

### Context
If developers were forced to manually instantiate `Rettle::Message.new` and manage `hops` or `origin` arrays inside their task blocks, task code would become coupled to internal messaging protocols. Furthermore, forgetting to wrap a payload would break downstream tasks relying on `.from`.

### Decision
Automate envelope ingestion and forwarding lifecycle inside `Task#send`:
1. **Ingestion (Source / Raw Payloads)**:
   When `task.send(payload)` receives an object that is not a `Rettle::Message`, it automatically constructs a new `Rettle::Message` initialized with:
   - `payload`: The raw domain object.
   - `from`: `task.name.to_s`.
   - `origin`: `task.name.to_s`.
   - `hops`: `[task.name.to_s]`.
   - `timestamp`: `Time.now`.
   - `metadata`: Any explicit metadata passed to `send(payload, metadata: {...})`.
2. **Forwarding (Intermediate Tasks)**:
   When `task.send(message)` receives an existing `Rettle::Message`:
   - It instantiates a new `Rettle::Message` preserving the existing `@origin`, `@timestamp`, and `@metadata`.
   - It updates `@from` to `task.name.to_s`.
   - It appends `task.name.to_s` to `@hops`.
3. **Explicit Overrides**:
   If a task creates an entirely new payload derived from an existing message, it can pass explicit provenance options:
   `task.send(transformed_data, origin: data.origin, metadata: data.metadata)`.

```mermaid
sequenceDiagram
    autonumber
    participant E as Extract Task ("extract_users")
    participant CH1 as Network Channel
    participant T as Transform Task ("mask_pii")
    participant CH2 as Network Channel
    participant L as Load Task ("load_warehouse")

    E->>CH1: task.send({ id: 1, email: "user@example.com" })
    Note over CH1: Auto-wrapped into Rettle::Message<br/>from: "extract_users", origin: "extract_users", hops: ["extract_users"]

    CH1->>T: task.each_recv do |data|
    Note over T: data.from == "extract_users"<br/>data[:id] == 1

    T->>CH2: task.send(data)
    Note over CH2: Auto-propagated Rettle::Message<br/>from: "mask_pii", origin: "extract_users", hops: ["extract_users", "mask_pii"]

    CH2->>L: task.each_recv do |data|
    Note over L: data.from == "mask_pii"<br/>data.origin == "extract_users"<br/>Insert data.raw into DB
```

### Consequences
* **Positive**:
  * Task implementations remain pure business logic; no envelope construction boilerplate is needed.
  * Lineage and provenance are tracked automatically and reliably without developer intervention.
* **Negative**:
  * Slight object allocation overhead on each intermediate `task.send`.

---

## ADR-MSG-004: Method Shadowing Precedence & `data.raw` Disambiguation

### Status
Accepted

### Context
Because `Rettle::Message` defines accessor methods (`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`), collisions occur if the underlying payload object also defines an accessor or method of the same name (e.g., an email record with a `from` attribute, or a database record with a `timestamp` column).

Without a strict resolution contract, callers might unintentionally access framework metadata instead of payload fields, or vice-versa.

### Decision
Establish strict accessor precedence and safe escape hatches:
1. **Wrapper Accessor Precedence**:
   - Explicit methods defined on `Rettle::Message` (`from`, `origin`, `hops`, `timestamp`, `metadata`, `raw`) take absolute precedence when called directly on the message instance.
   - `data.from` always returns the sending task's name (`String`).
   - `data.raw` always returns the underlying payload object (`__getobj__`).
2. **Safe Attribute Access via Indexing**:
   - For Hash-like payloads: `data[:from]` delegates directly to the underlying hash via `[]`, correctly retrieving payload attributes.
3. **Unambiguous Payload Access via `data.raw`**:
   - For Object-like payloads (Structs, models): `data.raw.from` guarantees direct invocation of the payload's `.from` method, bypassing the delegator completely.
   - Bulk database loaders or batch exporters should call `data.raw` to extract unadorned domain models before passing to batch APIs.

### Consequences
* **Positive**:
  * Guaranteed determinism for pipeline infrastructure; framework methods cannot be hijacked by arbitrary domain data.
  * Seamless escape hatch (`data.raw` or `data[:key]`) prevents attribute collisions from blocking application logic.
* **Negative**:
  * Developers accessing colliding methods on custom domain objects must know to use `data.raw.<method>`.

---

## ADR-MSG-005: IPC Transport Compatibility via Standard `Marshal` Serialization

### Status
Accepted

### Context
Rettle currently runs thread workers with either `:queue` or `:pipe` channels. Pipe framing does not imply process workers; their design is deferred.

When messages cross process boundaries over `:pipe`:
1. Objects must serialize into byte streams cleanly without custom C extensions or third-party binary schemas.
2. The delegation relationship and all instance variables (`@from`, `@origin`, `@hops`, `@timestamp`, `@metadata`) must survive serialization and reconstitution without loss of fidelity.

### Decision
Standardize on Ruby's built-in `Marshal` serialization:
* `Rettle::Message` inherits from `SimpleDelegator`, which is natively supported by Ruby's `Marshal.dump` and `Marshal.load`.
* `Marshal` preserves all instance variables on the delegator instance as well as the wrapped payload object graph.
* When transmitted over `Rettle::Network` with `type: :pipe`, messages are framed using length-prefixed hex-encoded `Marshal` serialization (as defined in `ADR-NET-003`).
* Deserialized messages in downstream child processes are fully functional `Rettle::Message` instances with active delegation and metadata intact.

### Consequences
* **Positive**:
  * Zero external serialization dependencies.
  * Consistent envelope serialization for the current channel transports.
  * Messages can be reconstructed from their serialized representation.
* **Negative**:
  * Declarative pipeline payloads must be serializable via Ruby `Marshal` for both queue snapshots and pipe framing; objects such as file descriptors or mutexes cannot be sent.

---

## Consolidated Subsystem References

This document formalizes the message architecture previously referenced across:
* `docs/prd.md`: Core DSL and Message Encapsulation requirements.
* `docs/message/prd.md`: Message Subsystem Detailed Requirements.
* `docs/task/adr.md` (Decision 8): Task-level transparent message wrapping.
* `docs/network/adr.md` (ADR-NET-008): Channel-level message wrapping and serialization.
