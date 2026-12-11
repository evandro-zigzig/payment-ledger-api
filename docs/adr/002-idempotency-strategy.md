# 002 — Idempotency via conditional write on DynamoDB


## Context

In a payment system, a client may retry a request (timeout, network failure,
retry logic). If the server creates a new transfer on every retry, the client
pays twice. **Idempotency** guarantees that N calls with the same key produce
the same effect as one.

## Decision

The client sends `transaction_id` in the body of `POST /v1/transfers`. The
`DynamoDBStore` (`internal/ledger/dynamodb.go`) writes the source account update,
destination account update and transfer item in one DynamoDB transaction. The
transfer item uses `attribute_not_exists(PK)` as a conditional expression.

If `TRANSFER#<transaction_id>` already exists, DynamoDB cancels the transaction
and returns `TransactionCanceledException`. The store classifies the third
cancellation reason as `ErrDuplicateTransfer`. The HTTP handler maps that error
to `409 Conflict`; it does not currently retrieve or return the original transfer.

## Consequences

### Positive

- **Atomic.** No race condition between "check" and "insert". DynamoDB guarantees
  only one write wins.
- **No distributed locks.** No Redis or ZooKeeper needed to coordinate.
- **Testable.** The `service_test.go` covers the duplicate-key path with an
  in-memory store, without DynamoDB.

> **Trade-off:** we gain atomic idempotency with zero coordination overhead —
> but we accept that `transaction_id` becomes the contract, and a reused key
> with a different payload returns `409 Conflict` instead of creating a transfer.

### Negative

- **TTL required.** Without TTL, keys accumulate forever. The table grows
  unbounded. (A TTL on the `created_at` attribute is planned.)
- **Client must send the transaction ID.** If the client omits it, validation
  rejects the request. `ledger.Service.CreateTransfer` performs this validation.
- **Payload mismatch is not reported in the response.** A reused key with a
  different amount or account currently returns `409 Conflict` without exposing
  the original transfer. Clients must treat the transaction ID as immutable.

### Risks

- **Transaction ID reused with a different payload.** If the client sends
  `tx-1` with 1000 USD and then 2000 USD, the second call returns
  `409 Conflict`. The key is the contract, but the payload mismatch is not
  included in the response. Mitigation: document that the transaction ID
  uniquely identifies the operation and reject mismatches explicitly in a future
  API version.

## Alternatives considered

- **Unique constraint on Aurora** — rejected because: (a) slower under high
  contention (index locks); (b) prone to deadlocks; (c) requires connection
  management.
- **Redis `SET NX`** — rejected because: (a) one more dependency to operate;
  (b) without durable persistence, lost on restart; (c) DynamoDB already does
  this natively.
- **Check-then-insert (`GetItem` + `PutItem`)** — rejected because: (a) not
  atomic — two concurrent calls can both pass `GetItem` and both `PutItem`;
  (b) classic race condition.

