# Payment Ledger API (simulated PIX)

**Status:** CI complete · Infrastructure & CD in a [separate repo](https://github.com/evandro-infra/payment-ledger-infra)

A Go microservice for **idempotent instant transfers** (simulated PIX), built with
layered architecture (dependency inversion at three seams) and a security-gated
CI pipeline. Part of a multi-region payment ledger system — see the
[infrastructure repo](https://github.com/evandro-infra/payment-ledger-infra) for
the AWS deployment.

## What this service does

- `POST /v1/transfers` — create an idempotent USD transfer by `transaction_id`
- `/livez` — liveness (process alive)
- `/readyz` — readiness (DynamoDB reachable)
- `/metrics` — Prometheus metrics

**Idempotency** is guaranteed by a DynamoDB transaction: the transfer item uses
`transaction_id` in `PK`, and its conditional put
(`attribute_not_exists(PK)`) prevents the same transaction from being settled
twice.

---

## Architecture

```text
┌──────────────────────────────────────────────┐
│              cmd/api/main.go                 │
│     (wires Service + Handler + server)       │
└──────────────────────┬───────────────────────┘
                       │
        ┌──────────────▼──────────────┐
        │        internal/httpapi     │
        │  Handler → transferService  │ (interface)
        └──────────────┬──────────────┘
                       │ implemented by
        ┌──────────────▼──────────────┐
        │        internal/ledger      │
        │  Service → TransferStore    │ (interface)
        │  DynamoDBStore → DynamoDBAPI│ (interface)
        └──────────────┬──────────────┘
                       │
                       ▼
                   [ DynamoDB ]
```

**Layered with dependency inversion:** HTTP concerns live in `internal/httpapi`;
business logic and persistence live in `internal/ledger`. Three interfaces
(`TransferStore`, `transferService`, `DynamoDBAPI`) invert the dependencies so
that:

- the `Service` depends on `TransferStore`, not on the concrete `DynamoDBStore`;
- the `Handler` depends on `transferService`, not on the concrete `Service`;
- the `DynamoDBStore` depends on `DynamoDBAPI`, not on the raw AWS SDK client.

This gives hexagonal-architecture benefits (testability, swappable adapters)
without the hexagonal folder overhead — appropriate for a project with one
adapter per type.

---

## Quickstart

### Prerequisites
- Go 1.26.11 or newer
- Docker (optional)
- AWS credentials available to the AWS SDK
- An existing DynamoDB table with the application's key structure
- Network access to AWS DynamoDB

### Run locally

```bash
git clone https://github.com/evandro-zizig/payment-ledger-api.git
cd payment-ledger-api
go mod download
go test -race ./...
AWS_REGION=us-east-1 \
DYNAMODB_TABLE=<table-name> \
WRITES_ENABLED=true \
go run ./cmd/api
```

App starts at `http://localhost:8080`.

The application exits if `DYNAMODB_TABLE` or `WRITES_ENABLED` is not set.
`WRITES_ENABLED` must be explicitly `true` or `false`.

| Variable | Required | Default | Description |
| :--- | :---: | :--- | :--- |
| `AWS_REGION` | No | `us-east-1` | AWS region used by the DynamoDB client |
| `DYNAMODB_TABLE` | Yes | — | DynamoDB table used for balances and transfers |
| `WRITES_ENABLED` | Yes | — | `true` enables writes; `false` puts the instance in standby |

`/readyz` returns `503` if DynamoDB is unreachable or writes are disabled.
`/livez` returns `200` independently of DynamoDB. This expected behavior keeps
a dependency outage from restarting healthy application processes.

### Test the API

```bash
# Liveness
curl http://localhost:8080/livez

# Create a transfer (idempotent)
curl -X POST http://localhost:8080/v1/transfers \
  -H "Content-Type: application/json" \
  -d '{"transaction_id":"test-1","source_account":"account-a","target_account":"account-b","amount_minor":1000,"currency":"USD"}'

# Same key → same transfer (idempotency)
curl -X POST http://localhost:8080/v1/transfers \
  -H "Content-Type: application/json" \
  -d '{"transaction_id":"test-1","source_account":"account-a","target_account":"account-b","amount_minor":1000,"currency":"USD"}'
```

Reusing `transaction_id` with a different payload currently returns `409`;
the original transfer is not replaced.

### Build the container

```bash
docker build -t payment-ledger-api:local .
docker run --rm -p 8080:8080 \
  -e AWS_REGION=us-east-1 \
  -e DYNAMODB_TABLE=<table-name> \
  -e WRITES_ENABLED=true \
  payment-ledger-api:local
```

### Build & security

| Aspect | Value |
| :--- | :--- |
| **Final image size** | ~6 MB (`distroless`, multi-stage) |
| **Runtime user** | `65532:65532` (`nonroot`) |
| **Base image** | `gcr.io/distroless/static-debian13:nonroot` |
| **Registry** | AWS ECR (pushed via OIDC) |
| **Security gates** | `gosec`, `govulncheck`, Trivy (`fs` + `image`) |

---

## CI pipeline

The CI is a funnel: `quality → security → build-push`. If any gate fails,
the next does not run.

| Workflow | What it does |
| :--- | :--- |
| `_quality.yml` | `go test -race`, `go vet`, `golangci-lint` |
| `_security.yml` | `gosec`, `govulncheck`, Trivy (fs) → SARIF |
| `_build-push.yml` | build → Trivy image scan (gate) → push to ECR via OIDC |
| `ci.yml` | orchestrates the funnel (only `main`/tags reach ECR) |

### Security gates

| Gate | Tool | Blocks on |
| :--- | :--- | :--- |
| SAST | `gosec` | `HIGH` |
| Go vulnerabilities | `govulncheck` | any known CVE |
| Dependencies (fs) | Trivy | `CRITICAL`, `HIGH` |
| Container image | Trivy | `CRITICAL`, `HIGH` |

**Zero static credentials:** GitHub Actions assumes an IAM role via OIDC
(scoped to `repo:evandro-zizig/payment-ledger-api:ref:refs/heads/main`).
Inside EKS, pods use IRSA for DynamoDB. No `AWS_ACCESS_KEY_ID` exists.

### Governance

- **CODEOWNERS** — protected paths require review
- **Branch protection** — PR + Code Owners review + status checks (`quality`, `security`)
- **Dependabot** — weekly updates for `gomod`, `docker`, `github-actions`

---

## Architecture decisions

- [ADR-001: Why DynamoDB over Aurora](docs/adr/001-why-dynamodb-over-aurora.md)
- [ADR-002: Idempotency strategy](docs/adr/002-idempotency-strategy.md)
- [ADR-003: Separate /livez and /readyz](docs/adr/003-health-check-strategy.md)

---

## Limitations and next steps

- **Authentication & authorization:** Not implemented. Do not expose this service to the internet or use it with real accounts.
- **Currency & ledger scope:** No currency exchange or transaction-history API. This version validates and settles only `USD`; account provisioning is outside the application.
- **Health check semantics:** `/readyz` checks DynamoDB table access and regional write authorization; it does not prove all business operations will succeed. Use `/livez` for liveness probes to avoid restarting containers during a temporary DynamoDB outage.
- **Multi-region & Game Days:** Idempotency is regional during replication windows. Active-passive failover, reconciliation, RTO/RPO targets, and rolling updates still need Game Day validation.
- **Repository boundary:** Application and infrastructure live in separate repositories. This repo contains code, contracts, tests, and CI; Terraform, EKS, IAM, Global Tables, DNS, and GitOps live in the [infrastructure repo](https://github.com/evandro-infra/payment-ledger-infra).
- **CI scope:** Current CI validates code and container images and pushes to ECR. It does not yet run integration tests against DynamoDB, measure load, or prove failover and rolling updates.
- **Persistence test coverage:** Integration tests currently use `fakeRepo`. The DynamoDB adapter does not yet have integration tests against DynamoDB Local.
- **CPU architecture:** No multi-arch build yet. Container images target `linux/amd64` only (`linux/arm64` / AWS Graviton support is planned).
