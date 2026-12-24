# Payment Ledger API operations runbook

## Scope and ownership

This runbook documents the application-side operational contract. Deployment
resources and their concrete values (cluster, namespaces, table names, IAM
roles, alarms, DNS and rollout strategy) are managed in the
[infrastructure repository](https://github.com/evandro-infra/payment-ledger-infra).
Keep environment-specific values there rather than duplicating them here.

The service does not implement authentication or authorization. Do not expose
it directly to the public internet.

## Runtime configuration

The process listens on port `8080`. It requires:

| Variable | Required | Behavior |
| :--- | :---: | :--- |
| `DYNAMODB_TABLE` | Yes | DynamoDB table name. Process startup fails when unset. |
| `WRITES_ENABLED` | Yes | Must be explicitly `true` or `false`. `false` disables transfer writes and makes readiness return `503`. |
| `AWS_REGION` | No | AWS SDK region; defaults to `us-east-1`. |

AWS credentials are loaded through the AWS SDK default credential chain. In
EKS, configure the workload identity/IRSA role in infrastructure; do not inject
long-lived access keys into the workload.

## DynamoDB requirements

The application uses a single DynamoDB table for account balances and transfer
records. The table must have string partition and sort key attributes named
`PK` and `SK`. Account items use keys `ACCOUNT#<account-id>` / `BALANCE`;
transfer items use `TRANSFER#<transaction_id>` / `META`.

The application performs `DescribeTable` for readiness and
`TransactWriteItems` to atomically debit the source account, credit the
destination account, and write the transfer record. The workload role therefore
needs the corresponding DynamoDB permissions, scoped to the required table.
Infrastructure owners should validate the exact IAM policy and table ARN for
each environment.

The code does not configure table creation, backups, point-in-time recovery,
TTL, capacity mode, alarms, or Global Tables. Infrastructure owners must decide
and document those settings. No TTL cleanup is currently implemented; do not
assume transfer records expire.

## Health checks and probes

| Endpoint | Expected behavior | Intended use |
| :--- | :--- | :--- |
| `GET /livez` | `200` while the HTTP process responds; does not check dependencies | Kubernetes liveness |
| `GET /readyz` | `200 HEALTHY` when writes are enabled and `DescribeTable` succeeds; `503 DEGRADED` when DynamoDB is unreachable; `503 STANDBY` when `WRITES_ENABLED=false` (expected in DR; no action required) | Kubernetes readiness and regional routing, if configured |
| `GET /healthz` | Same behavior as `/readyz`; legacy compatibility endpoint | Deprecated; use `/readyz` |

The readiness endpoint uses a 2-second context timeout for its DynamoDB check.
Choose probe intervals and thresholds in the infrastructure repository based
on the deployment's failure-detection and recovery objectives. Do not use
readiness as proof that DynamoDB transactional writes are authorized or
available.

## Logs and metrics

- Application logs are structured JSON written to standard output.
- Transfer processing logs include `transaction_id`, amount, currency and
  region. Apply the organization's access controls and retention policy.
- Prometheus metrics are exposed at `GET /metrics`:
  - `banking_transfers_settled_total` by region and currency.
  - `banking_transfers_duplicates_blocked_total` by region.
  - `banking_transfer_duration_seconds` by region.
- The application does not define alert thresholds. Configure dashboards and
  alarms in the infrastructure/monitoring repository.

## Deployment and rollback checklist

The CI workflow publishes an image tagged with the commit SHA after quality,
security and image-scan gates pass. Before promoting a release, verify in the
infrastructure repository that:

1. The target image tag/digest is the intended build.
2. The workload has the required environment variables and AWS workload
   identity.
3. The DynamoDB table schema and IAM policy match this runbook.
4. Readiness and liveness probes target the correct endpoints.
5. The deployment and rollback procedure has been exercised for the target
   environment.

Roll back by restoring the previously approved image reference through the
infrastructure deployment process. Do not treat a successful image push as
proof that a deployment, failover, or rollback has been validated.

## Troubleshooting

| Symptom | Checks |
| :--- | :--- |
| Process exits during startup | Confirm `DYNAMODB_TABLE` is set and `WRITES_ENABLED` is exactly `true` or `false`; inspect startup logs. |
| `/livez` succeeds but `/readyz` returns `503 STANDBY` | Expected in DR (`WRITES_ENABLED=false`). No action unless the region is supposed to be active. |
| `/livez` succeeds but `/readyz` returns `503 DEGRADED` | Check `AWS_REGION`, table name, network access, and workload identity. Inspect application logs for `DescribeTable` errors. |
| Transfer requests return `503` | If body says "escritas desativadas nesta regiao": `WRITES_ENABLED=false` (expected in DR). If body says "falha temporaria na base de dados": check DynamoDB reachability and transactional write permissions; inspect logs. |
| Transfer requests return `409` | The `transaction_id` already exists. The API does not return the original transfer. |
| Transfer requests return `422` | Check that the source account exists and has sufficient USD balance, and that the destination account exists with USD currency. |

Multi-region idempotency, reconciliation, failover, and recovery objectives
require validation in the infrastructure environment. The application alone
does not guarantee zero data loss or exactly-once behavior across regions.


#test