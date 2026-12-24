# 001 — DynamoDB over Aurora for the idempotency store

**Status:** Accepted


## Context

The `payment-ledger-api` must persist transfers and prevent duplicate transfer
side effects for the same `transaction_id` **within a single DynamoDB region**.
Global Tables replicate asynchronously and do not provide cross-region
transactions; cross-region duplicate protection depends on infrastructure
write-routing and failover. The access pattern is **by key** (the transaction
ID), with single-digit millisecond latency and multi-region replication.

Two options were considered: **DynamoDB** (key-value, managed) and **Aurora
PostgreSQL** (relational, ACID).


## Decision

We use DynamoDB as a single-table store for account balances and transfer records.
Account items use `PK = ACCOUNT#<account_id>`, `SK = BALANCE`. Transfer items
use `PK = TRANSFER#<transaction_id>`, `SK = META`. The `SK` distinguishes item
types within the table.

The adapter (`DynamoDBStore` in `internal/ledger/dynamodb.go`) implements the
`TransferStore` interface defined in `internal/ledger/model.go`. The service
(`Service` in `internal/ledger/service.go`) depends on `TransferStore`, not on
the concrete `DynamoDBStore`. This is **dependency inversion** — swapping
DynamoDB for Aurora means writing a new `TransferStore` implementation, without
touching `service.go`.

Each transfer is written in a single `TransactWriteItems` with three items: (a) Update on the 
source account `PK = ACCOUNT#<source>`, `SK = BALANCE` with `attribute_exists(balance_minor) 
AND balance_minor >= :amount AND currency = :currency`; (b) Update on the destination account `PK = ACCOUNT#<target>`, `SK = BALANCE` with `attribute_exists(balance_minor) AND currency = :currency`; 
(c) Put of the transfer record `PK = TRANSFER#<transaction_id>`, `SK = META` with `attribute_not_exists(PK)`. The conditional put on (c) is the idempotency guarantee; if it fails, the transaction cancels and no balance is moved. The same `:amount` value is used for both account updates, so conservation of value is structural.



## Consequences

### Positive

- **Low-latency key access:** Validate end-to-end latency against the service
  objectives under expected load.
- **Atomic conditional write:** Idempotency is enforced by DynamoDB, not by
  application-level locking.
- **Global Tables:** Managed replication between infrastructure-configured
  regions, without application-managed replicas. Replication and failover
  behavior must be validated in the infrastructure environment.
- **No server to operate:** No patching, backups, or manual failover.
- **Testable service:** The `Service` can be tested against an in-memory
  `TransferStore` (already done in `service_test.go`) without AWS.

> **Trade-off:** we gain latency, atomic idempotency, and testability — but we
> give up full ACID transactions, synchronous replication, and predictable cost
> at scale.

### Negative

- **Not a full ACID ledger:** DynamoDB is key-value, not relational. Ad-hoc
  queries and reporting are limited.
- **Asynchronous replication:** RPO is not guaranteed to be 0s. In-flight
  transactions may be lost during a failover.
- **Unpredictable cost at scale:** Pay-per-request can become expensive under
  sustained high traffic.

### Risks

- **Transaction loss during failover.** Mitigation: idempotency (client retries
  safely) + reconciliation (planned).
- **Three interfaces to maintain:** `TransferStore` and `DynamoDBAPI` in the
  `ledger` package; `transferService` in `internal/httpapi`. The `DynamoDBAPI`
  interface abstracts the AWS SDK client; the `transferService` interface
  abstracts the `Service` from the `Handler`.


## Alternatives considered

- **Aurora PostgreSQL.** Rejected because: (a) managing connections, migrations,
  and replica failover adds operational complexity; (b) idempotency would require
  a `UNIQUE constraint` + `ON CONFLICT DO NOTHING`, which is slower under
  contention and prone to deadlocks; (c) Aurora Global Database is more expensive
  and replicates slower than DynamoDB Global Tables.
- **Event sourcing (Kafka + materialized views).** Rejected because: (a) the
  complexity is disproportionate to the scope; (b) it would require operating
  Kafka, a schema registry, and consumers; (c) the goal is to demonstrate
  idempotency, not event sourcing.