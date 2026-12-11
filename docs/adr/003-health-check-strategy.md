# 003 — Separate /livez and /readyz endpoints


## Context

Kubernetes has two probes: **liveness** (is the process alive?) and **readiness**
(can the process serve requests?). If they share one endpoint, a temporary
DynamoDB failure restarts pods unnecessarily. The Route 53 health check (in the
infra repo) also needs an endpoint that reflects real regional health.

## Decision

- **`/livez`** — returns `200` if the HTTP process is alive. **Does not check
  dependencies.** Implemented by `Handler.livenessCheck`.
- **`/readyz`** — calls `Service.Check`, which calls `TransferStore.Check`
  (a DynamoDB `DescribeTable` call, or equivalent). Returns `200` if reachable,
  `503` if not. Implemented by `Handler.healthCheck`.

The `Service` also has a `writesEnabled` flag (passed to `NewService`). If
`writesEnabled=false` (for example, an intentionally standby instance),
`Service.Check` signals that the region is not configured to accept writes —
which is exactly what the Route 53 health check needs to trigger a failover.
This flag does not independently validate IAM authorization or DynamoDB write
permissions.

The Kubernetes **liveness probe** targets `/livez`. The **readiness probe**
targets `/readyz`. The Route 53 health check targets `/readyz`.

## Consequences

### Positive

- **DynamoDB failure does not restart pods.** `/livez` stays `200`; `/readyz`
  returns `503`; Kubernetes marks the pod "not ready" but does not kill it.
- **Route 53 failover is precise.** The health check sees `503` when DynamoDB
  is unreachable or `WRITES_ENABLED=false`, and Route 53 can shift traffic
  according to the infrastructure failover configuration. The endpoint does
  not verify DynamoDB write authorization.
- **Easier debugging.** If `/livez` fails, the process is the problem. If
  `/readyz` fails, the dependency (or the `writesEnabled` flag) is the problem.

> **Trade-off:** we gain precise failure isolation and correct failover behavior
> — but we accept two endpoints to maintain, a small per-check cost on `/readyz`,
> and an extra `writesEnabled` flag on the service.

### Negative

- **Two endpoints to maintain.** More code, more tests.
- **`/readyz` has a cost.** Each call runs a `DescribeTable` — small but non-zero
  cost. A health check every 10s is 6 calls/minute.
- **`/livez` does not detect deadlocks.** If the event loop is blocked but the
  process is alive, `/livez` returns `200` and Kubernetes does not restart.

### Risks

- **`/readyz` too slow.** `DescribeTable` can be slow. A timeout ensures the
  health check does not block indefinitely.
- **Readiness does not guarantee writes will succeed.** It checks that the
  DynamoDB `DescribeTable` call succeeds and that writes are enabled in the
  application configuration. IAM permissions and transactional write
  availability are not tested by this probe.
- **`/livez` too permissive.** If the process is alive but the event loop is
  blocked (deadlock), `/livez` returns `200` and Kubernetes does not restart.
  **Accepted trade-off** — neither probe detects a blocked event loop;
  `/readyz` checks DynamoDB reachability and the `writesEnabled` configuration
  only.

## Alternatives considered

- **Single `/healthz` endpoint** — rejected because: (a) a DynamoDB failure
  restarts pods, making the incident worse; (b) Route 53 cannot distinguish
  "process alive" from "region healthy".
- **`/readyz` checking more dependencies** (e.g., ECR, S3) — rejected because:
  (a) per-check cost rises; (b) the goal is to verify the critical dependency
  (DynamoDB), not every service.