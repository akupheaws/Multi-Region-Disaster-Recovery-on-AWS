# Northline Supply on AWS

Northline Supply is a Black Friday storefront for a two-Region disaster recovery lab. Shoppers use one HTTPS address. N. Virginia (`us-east-1`) normally serves them, and Oregon (`us-west-2`) runs a warm storefront and checkout API ready to take over. The lab uses synthetic inventory and receipts.

[Project guide](docs/project-guide.md) · [Deployment and game-day runbook](docs/aws-runbook.md) · [YouTube recording script](docs/youtube-recording-script.md) · [Editable architecture diagram](https://lucid.app/lucidchart/34ce0487-e7ef-4a19-ab47-79ac549a791d/edit?referringApp=chatgpt&page=architecture)

## Preview locally

With Node.js 22 or newer, run `./scripts/local.sh` and open [the storefront](http://127.0.0.1:3000). Add two items to your bag and place a test order. This preview uses in-memory storage and resets on restart.

```bash
npm ci --prefix app/checkout-api
./scripts/test-app.sh
./scripts/package-probe.sh
terraform -chdir=infra init -backend=false
terraform -chdir=infra fmt -check -recursive
terraform -chdir=infra validate
terraform -chdir=infra test
```

The app tests use a temporary loopback PostgreSQL server when `pg_config`, `initdb`, and `pg_ctl` are installed. They check multi-item stock reservations, concurrent retries from both Regions, rollback, restricted checkout and read-only writer detection. Terraform tests use mocked AWS resources.

## Architecture

![Northline Supply AWS disaster recovery architecture by Dieudonne Akuphe](docs/northline-aws-architecture.png)

- **Route 53** answers for the shared store hostname with the healthy regional Application Load Balancer. Each regional HTTPS probe reaches the storefront and its local checkout API via `/traffic-ready`. `/api/status` reports database readiness independently.
- **ECS on Fargate** runs the storefront and checkout as separate services in each Region. An internet-facing ALB presents an ACM certificate. An internal ALB forwards requests to private checkout tasks. Target tracking scales each service between two and six tasks after its first release.
- **Aurora Global Database** spans both Regions. The checkout APIs use its stable writer hostname, private VPC peering, and verified TLS. The checkout transaction reserves stock for the entire bag and records one receipt under the customer's UUID. Retries use the same UUID.
- **AWS Application Recovery Controller** promotes the Oregon cluster after a West-side observer confirms loss of the East application and database path and verifies West can take over. Aurora replicates asynchronously, so the game-day ledger measures which acknowledged receipts survived a forced writer promotion.

The [runbook](docs/aws-runbook.md) covers provisioning, GitHub OIDC, deployments, fault injection, evidence, failback, and teardown. The [script](docs/youtube-recording-script.md) includes narration, screen cues, and fields for measured results.

## Deploy from GitHub Actions

Complete the one-time OIDC setup in the AWS Console and copy the CloudFormation output into `AWS_LAB_SETTINGS` in GitHub. Then use **Provision AWS lab** for Terraform, **Deploy AWS storefront and checkout** to release the app, and **AWS failover game day** for recovery drills and the Locust load test. The workflows retrieve the checkout code and lab settings from AWS. [Console and GitHub setup](docs/aws-runbook.md)

GitHub Actions builds the storefront and checkout Docker images and scans both with Trivy. A high or critical finding with a published fix stops the release. The workflow saves the scan reports, then uses OIDC to assume the AWS deployment role and publishes the scanned images to both regional ECR registries. ECS releases use the ECR digests and verify checkout through the regional and shared URLs.

[Pipeline, OIDC, and UUID details](docs/project-guide.md)

## Repository layout

| Path | Contents |
| --- | --- |
| `app/storefront` | Storefront, catalog, shopping bag, and regional status |
| `app/checkout-api` | Private Node.js checkout service, PostgreSQL schema, and one-off migration |
| `infra` | OIDC bootstrap template, two regional Terraform stacks, Route 53, Aurora, and recovery automation |
| `.github/workflows` | Validation, infrastructure provisioning, image scans and release, and recovery and load tests |
| `scripts` | Local preview, setup, release, drill, verification, and receipt reconciliation |
| `load` | Locust Black Friday workload |
| `output/pdf` | Printable runbook and recording script |
