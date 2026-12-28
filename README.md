# Payment Ledger API

[![CI](https://github.com/evandro-zigzig/payment-ledger-api/actions/workflows/ci.yml/badge.svg)](https://github.com/evandro-zigzig/payment-ledger-api/actions/workflows/ci.yml)

**Status:** CI complete · Infrastructure & CD in a [separate repo](https://github.com/evandro-infra/payment-ledger-infra)

A Go microservice for USD account transfers, built with layered architecture
(dependency inversion at three seams) and a security-gated CI pipeline. Part
of a multi-region payment ledger system — see the
[infrastructure repo](https://github.com/evandro-infra/payment-ledger-infra) for
the AWS deployment.

- Scans code, dependencies and image for CVEs and secrets; failures block the release.
- GitHub Actions accesses AWS via OIDC, no static credentials.
- Multi-stage, distroless, non-root container image.

## What this service does

- `POST /v1/transfers` — create a USD transfer, deduplicated by `transaction_id`
- `/livez` — liveness (process alive)
- `/readyz` — readiness (writes enabled and DynamoDB table reachable)
- `/metrics` — Prometheus metrics

A valid request for a `transaction_id` can settle the transfer once in a
DynamoDB region. Reusing the same ID in that region returns `409 Conflict`;
the API does not return the original transfer. Cross-region duplicate
protection depends on the infrastructure's write-routing and failover strategy.
DynamoDB's conditional write inside a transaction prevents the same regional
transfer from being settled twice.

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
- Go 1.26.12 or newer
- Docker (optional)
- AWS credentials available through the AWS SDK credential chain
- An existing DynamoDB table with string partition and sort keys named `PK` and `SK`
- Network access to the configured AWS DynamoDB endpoint

### Run locally

```bash
git clone https://github.com/evandro-zigzig/payment-ledger-api.git
cd payment-ledger-api
go mod download
go test -race ./...
export AWS_REGION=us-east-1
export DYNAMODB_TABLE=payment-ledger
export WRITES_ENABLED=true
go run ./cmd/api
```

App starts at `http://localhost:8080`.

`DYNAMODB_TABLE` and `WRITES_ENABLED` are required; the process exits if either
is missing or `WRITES_ENABLED` is not exactly `true` or `false`. `AWS_REGION` is
optional and defaults to `us-east-1`.

`/readyz` returns `503` if writes are disabled or DynamoDB `DescribeTable` fails.
It does not verify transactional write permissions. `/livez` returns `200`
independently of DynamoDB, so dependency failures do not restart a live process.

The Makefile targets use `WRITES_ENABLED=false` by default. To run locally with
transfers enabled, set the table and explicitly enable writes:

```bash
make run DYNAMODB_TABLE=payment-ledger WRITES_ENABLED=true
```

### Test the API

Before running the transfer example, provision `account-a` and `account-b` in
DynamoDB. The source account must have at least 1,000 minor units (USD 10.00)
available.

```bash
# Liveness
curl http://localhost:8080/livez

# Create a USD transfer
curl -X POST http://localhost:8080/v1/transfers \
  -H "Content-Type: application/json" \
  -d '{"transaction_id":"test-1","source_account":"account-a","target_account":"account-b","amount_minor":1000,"currency":"USD"}'

# Reusing a transaction ID returns 409 Conflict
curl -X POST http://localhost:8080/v1/transfers \
  -H "Content-Type: application/json" \
  -d '{"transaction_id":"test-1","source_account":"account-a","target_account":"account-b","amount_minor":1000,"currency":"USD"}'
```

### Build the container

```bash
docker build -t payment-ledger-api:local .
docker run --rm -p 8080:8080 \
  -e AWS_REGION=us-east-1 \
  -e DYNAMODB_TABLE=payment-ledger \
  -e WRITES_ENABLED=true \
  -e AWS_ACCESS_KEY_ID \
  -e AWS_SECRET_ACCESS_KEY \
  -e AWS_SESSION_TOKEN \
  payment-ledger-api:local
```

Use temporary AWS credentials from the environment for local container runs;
never commit AWS credentials.

### Build & security

| Aspect | Value |
| :--- | :--- |
| **Final image size** | ~6 MB (`distroless`, multi-stage) |
| **Runtime user** | `65532:65532` (`nonroot`) |
| **Base image** | `gcr.io/distroless/static-debian13:nonroot` |
| **Registry** | AWS ECR (pushed via OIDC) |
| **Security gates** | `Gitleaks`, `gosec`, `govulncheck`, Trivy (`fs` + `image`) |

---

## CI pipeline

The CI is a funnel: `quality → security → build-push`. If any gate fails,
the next does not run.

| Workflow | What it does |
| :--- | :--- |
| `_quality.yml` | `go test -race`, `go vet`, `golangci-lint`, `Sonarcloud` |
| `_security.yml` | `Gitleaks`, `gosec`, `govulncheck`, Trivy (fs) → SARIF |
| `_build-push.yml` | build → Trivy image scan (gate) → push to ECR via OIDC |
| `ci.yml` | orchestrates the funnel (only `main` reach ECR) |

### Security gates

| Gate | Tool | Blocks on |
| :--- | :--- | :--- |
| Code quality | Sonarcloud | failed Quality Gate |
| Secrets | Gitleaks | any detected secret |
| SAST | `gosec` | `HIGH` |
| Go vulnerabilities | `govulncheck` | any known CVE |
| Dependencies (fs) | Trivy | `CRITICAL`, `HIGH` |
| Container image | Trivy | `CRITICAL`, `HIGH` |

**Zero static credentials:** GitHub Actions assumes an IAM role via OIDC. The
role trust policy in the infrastructure repository must scope the subject to
`repo:evandro-zigzig/payment-ledger-api:ref:refs/heads/main`. Inside EKS, pods
use IRSA for DynamoDB. No `AWS_ACCESS_KEY_ID` should be configured.

### Required configuration

Before the pipeline can publish the image, these must exist: 

| Name | Where | Purpose |
| :--- | :--- | :--- |
| `ci-payment-api-oidc-role` | `IAM` |  let github actions push the images to ecr |
| `payment-ledger-api` | `ECR` | store the docker images |
| `identity provider`| `IAM` | make AWS trust temporary github's OIDC token |
| `SONAR_TOKEN` | repository-secret | authenticate the pipeline to SonarCloud |

### Governance

- **CODEOWNERS** — protected paths require review
- **Branch protection** — PR + Code Owners review + status checks (`quality`, `security`)
- **Dependabot** — weekly updates for `gomod`, `docker`, `github-actions`

---

## Architecture decisions

- [ADR-001: Why DynamoDB over Aurora](docs/adr/001-why-dynamodb-over-aurora.md)
- [ADR-002: Idempotency strategy](docs/adr/002-idempotency-strategy.md)
- [ADR-003: Separate /livez and /readyz](docs/adr/003-health-check-strategy.md)
- [Operations runbook](docs/operations-runbook.md)
- [OpenAPI specification](api/openapi.yaml)

---

## Limitations and next steps

- **Authentication & authorization:** Not implemented. Do not expose this service to the internet or use it with real accounts.
- **Currency & ledger scope:** Only USD transfers are accepted. There is no currency exchange or transaction lookup API; account provisioning is outside the application.
- **Health check semantics:** `/readyz` checks that writes are enabled and DynamoDB `DescribeTable` succeeds. It does not validate IAM authorization for writes or prove that every transfer will succeed. Use `/livez` for liveness probes to avoid restarting containers during a temporary DynamoDB outage.
- **Multi-region & Game Days:** Idempotency is regional during replication windows. Active-passive failover, reconciliation, RTO/RPO targets, and rolling updates still need Game Day validation.
- **Repository boundary:** Application and infrastructure live in separate repositories. This repo contains code, contracts, tests, and CI; Terraform, EKS, IAM, Global Tables, DNS, and GitOps live in the [infrastructure repo](https://github.com/evandro-infra/payment-ledger-infra).
- **CI scope:** Current CI validates code and container images and pushes to ECR. It does not yet run integration tests against DynamoDB, measure load, or prove failover and rolling updates.
- **Persistence test coverage:** Integration tests currently use `fakeRepo`. The DynamoDB adapter does not yet have integration tests against DynamoDB Local.
- **CPU architecture:** No multi-arch build yet. Container images target `linux/amd64` only (`linux/arm64` / AWS Graviton support is planned).
