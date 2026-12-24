# 002 — Duplicate transfer protection via DynamoDB transaction

**Status:** Accepted

## Context

Clients may retry a transfer after a timeout or network failure. Within a
single DynamoDB region, the service must prevent the same transaction from
debiting and crediting accounts more than once.

## Decision

The client supplies `transaction_id` in the JSON body of `POST /v1/transfers`.
The `DynamoDBStore` writes the source-account debit, destination-account
credit, and transfer record in a single regional `TransactWriteItems` request.
The transfer item uses the key `TRANSFER#<transaction_id>` and a conditional
put (`attribute_not_exists(PK)`).

If that transfer item already exists, DynamoDB cancels the transaction. The
store classifies the transfer-record condition failure as
`ErrDuplicateTransfer`; the HTTP handler returns `409 Conflict` with
`DUPLICATE_IGNORED`. The API does not retrieve or return the original transfer.
The transaction prevents a duplicate side effect within that region, but 
retries do not receive the same success response.

When multiple transaction conditions fail simultaneously (for example, a
duplicate `transaction_id` and an insufficient source balance), the store
checks the transfer-record condition first. The client receives `409 Conflict`
with `DUPLICATE_IGNORED` — not `422` — because a transfer that has already
been processed is a terminal state; the current balance is irrelevant to an
operation that will not be re-executed. This precedence is verified by
`TestDynamoDBStoreClassifiesTransactionConditions`.

Source: `internal/ledger/dynamodb.go:104-125`.


## Consequences

### Positive

- **Atomic.** The account updates and transfer record are one transaction. A
  duplicate transfer record prevents the transaction from applying its account
  updates.
- **No distributed locks.** No Redis or ZooKeeper needed to coordinate.
- **Testable.** The service and DynamoDB adapter have unit tests using fakes.

> **Trade-off:** we prevent duplicate transfer side effects atomically, but
> retries for an already processed transaction return `409 Conflict` rather
> than the original success response.

### Negative

- **Client must send a transaction ID.** Empty IDs are rejected by
  `ledger.Service.CreateTransfer`.
- **Payload mismatch is not reported separately.** Reusing an ID with different
  accounts or amount returns `409 Conflict`; the response does not identify
  whether the original request payload matched.
- **Records do not expire automatically.** No TTL cleanup is implemented;
  retention and any future cleanup policy must account for the idempotency
  window and operational reconciliation requirements.

### Risks

- **Transaction ID reused with a different payload.** A client may interpret
  `409 Conflict` as a transient failure and retry indefinitely. Mitigation:
  document that `transaction_id` uniquely identifies an operation and treat
  `409` as a terminal duplicate response.
- **Concurrent writes in different regions.** Global Tables replication is
  asynchronous and does not provide a cross-region transaction. The same
  `transaction_id` may be accepted in separate regions during a replication
  window. Mitigation: enforce a single write region or validate the failover
  and reconciliation strategy in infrastructure Game Days.

## Alternatives considered

- **Unique constraint on Aurora** — not selected because the service already
  uses DynamoDB for atomic account updates and transfer persistence.
- **Redis `SET NX`** — not selected because it would add another persistence
  dependency and would not make the account balance updates atomic with the
  transfer record.
- **Check-then-write** — not selected because separate reads and writes cannot
  guarantee that the balance changes and transfer record are applied atomically.

