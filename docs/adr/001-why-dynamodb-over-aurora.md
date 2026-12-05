# 001 — DynamoDB over Aurora for the idempotency store


## Context

The `payment-ledger-api` must persist transfers and guarantee **idempotency**:
two calls with the same `Idempotency-Key` must never create two transfers. The
access pattern is **by key** (the idempotency key), with single-digit millisecond
latency and multi-region replication.

Two options were considered: **DynamoDB** (key-value, managed) and **Aurora
PostgreSQL** (relational, ACID).

## Decision

We use **DynamoDB** as the idempotency store and transfer registry. The
partition key (`pk`) is the `Idempotency-Key`. Writes are **conditional**
(`attribute_not_exists(pk)`) — atomic, with no race conditions.

The adapter (`DynamoDBStore` in `internal/ledger/dynamodb.go`) implements the
`TransferStore` interface defined in `internal/ledger/model.go`. The service
(`Service` in `internal/ledger/service.go`) depends on `TransferStore`, not on
the concrete `DynamoDBStore`. This is **dependency inversion** — swapping
DynamoDB for Aurora means writing a new `TransferStore` implementation, without
touching `service.go`.

## Consequences

### Positive

- **Predictable latency** (single-digit ms) per key.
- **Atomic conditional write** — idempotency is enforced by DynamoDB, not by
  application-level locking.
- **Global Tables** — managed replication to `us-west-2`, no replica management.
- **No server to operate** — no patching, backups, or manual failover.
- **Testable service.** The `Service` can be tested against an in-memory
  `TransferStore` (already done in `service_test.go`) without AWS.

> **Trade-off:** we gain latency, atomic idempotency, and testability — but we
> give up full ACID transactions, synchronous replication, and predictable cost
> at scale.

### Negative

- **Not a full ACID ledger.** DynamoDB is key-value, not relational. Ad-hoc
  queries and reporting are limited.
- **Asynchronous replication.** RPO is not guaranteed to be 0s. In-flight
  transactions may be lost during a failover.
- **Unpredictable cost at scale.** Pay-per-request can become expensive under
  sustained high traffic.

### Risks

- **Transaction loss during failover.** Mitigation: idempotency (client retries
  safely) + reconciliation (planned).
- **Two interfaces to maintain** (`TransferStore` and `DynamoDBAPI`). The
  `DynamoDBAPI` interface abstracts the AWS SDK client, allowing the store to
  be tested against a mock without live AWS credentials.

## Alternatives considered

- **Aurora PostgreSQL** — rejected because: (a) managing connections, migrations,
  and replica failover adds operational complexity; (b) idempotency would require
  a `UNIQUE constraint` + `ON CONFLICT DO NOTHING`, which is slower under
  contention and prone to deadlocks; (c) Aurora Global Database is more expensive
  and replicates slower than DynamoDB Global Tables.
- **Event sourcing (Kafka + materialized views)** — rejected because: (a) the
  complexity is disproportionate to the scope; (b) it would require operating
  Kafka, a schema registry, and consumers; (c) the goal is to demonstrate
  idempotency, not event sourcing.