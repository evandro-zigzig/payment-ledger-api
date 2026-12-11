# 002 — Idempotency via conditional write on DynamoDB


## Context

In a payment system, a client may retry a request (timeout, network failure,
retry logic). If the server creates a new transfer on every retry, the client
pays twice. **Idempotency** guarantees that N calls with the same key produce
the same effect as one.

## Decision

The client sends an `Idempotency-Key` in the body of `POST /v1/transfers`. The
`DynamoDBStore` (`internal/ledger/dynamodb.go`) performs a **conditional write**:


If the `pk` (the idempotency key) already exists, DynamoDB returns
`ConditionalCheckFailedException`. The store translates it via
`classifyTransactionError` to `ErrDuplicateIdempotencyKey`. The `Service`
(`internal/ledger/service.go`), on seeing this error, calls `TransferStore.Get`
by the same key and returns the existing transfer — **the same response** the
client received the first time.

## Consequences

### Positive

- **Atomic.** No race condition between "check" and "insert". DynamoDB guarantees
  only one write wins.
- **No distributed locks.** No Redis or ZooKeeper needed to coordinate.
- **Testable.** The `service_test.go` covers the duplicate-key path with an
  in-memory store, without DynamoDB.

> **Trade-off:** we gain atomic idempotency with zero coordination overhead —
> but we accept that the `Idempotency-Key` becomes the contract, and a key reused
> with a different payload returns the original transfer (not the new one).

### Negative

- **TTL required.** Without TTL, keys accumulate forever. The table grows
  unbounded. (A TTL on the `created_at` attribute is planned.)
- **Client must send the key.** If the client omits it, idempotency does not
  work. The validation in `httpapi/handler.go` (`if req.IdempotencyKey == ""`)
  is mandatory.
- **Payload mismatch is not detected.** A reused key with a different amount
  returns the original transfer. Clients must treat the key as immutable.

### Risks

- **Key reused with a different payload.** If the client sends `key-1` with
  1000 EUR and then 2000 EUR, the second call returns the original transfer
  (1000 EUR). **This is correct behavior** — the key is the contract. But it can
  confuse clients. Mitigation: document that the key uniquely identifies the
  operation.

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

