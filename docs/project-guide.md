# Northline Supply project guide

This lab runs a Black Friday storefront in N. Virginia and Oregon. Route 53 keeps one HTTPS hostname available, ECS Fargate runs both regional deployments, and Aurora Global Database carries order data across Regions. The failover exercises use synthetic purchases.

[Architecture diagram](northline-aws-architecture.png) · [Deployment and recovery runbook](aws-runbook.md) · [YouTube recording script](youtube-recording-script.md)

## How a request reaches checkout

1. Route 53 normally answers for the Virginia Application Load Balancer. It uses the two direct regional `/traffic-ready` checks to select a healthy endpoint. At the apex of the delegated `shop.akuphecloud.com` zone it uses failover A aliases. The shopper's browser keeps the same HTTPS hostname during failover.
2. A regional public ALB presents its ACM certificate and serves the Node.js storefront on Fargate. The storefront serves the product catalog and forwards checkout requests to that Region's internal ALB.
3. The private checkout API uses the Aurora Global Database writer endpoint over TLS. VPC peering lets either Region reach the current writer. Browsing uses the regional catalog, and `/api/status` reports checkout writer readiness.
4. During combined loss of the Virginia application and writer path, the Oregon observer checks that Oregon is ready. CloudWatch can then trigger ARC Region switch to promote the Oregon Aurora cluster. Use the runbook to record the DNS change and the first confirmed Oregon order.

## What runs in Docker and ECS

| Image | Code | ECS responsibilities |
| --- | --- | --- |
| Storefront | [`app/storefront`](../app/storefront/) | Serve the catalog and cart at port 3000, report regional health, and proxy order requests |
| Checkout | [`app/checkout-api`](../app/checkout-api/) | Validate and save orders at port 8080. The same image supplies the one-off schema initialization task. |

GitHub Actions builds Linux/amd64 images for the Fargate task definitions in [`compute.tf`](../infra/modules/region/compute.tf). The final images use patched Debian packages, the Node.js runtime, and the files each service needs. The checkout build installs its dependencies with npm in a separate stage. Both services run as the non-root `node` user with a read-only root filesystem in ECS. Checkout receives its regional runtime credential from Secrets Manager when its task starts. Use the same shop hostname in both Regions to keep the browser's cart and pending order available during the switch.

## How the order UUID works

A new checkout gets a UUID v4 from the browser using `crypto.randomUUID()`. The browser stores the pending order ID and items with the cart so it can retry after a timeout, failed server response, or page reload. The test observer and Locust workload also generate UUIDs for new orders.

The API validates the ID and Aurora stores it as a PostgreSQL `uuid` primary key. Stock reservation and receipt creation happen in one transaction. A first successful checkout returns HTTP 201. A repeated UUID with the same cart returns the saved receipt with HTTP 200. Reusing it with a different cart returns HTTP 409.

The receipt lookup and reconciliation tools use those IDs to compare acknowledged orders with the recovered database. After an unplanned Aurora promotion, an order acknowledged before replication caught up can be absent from the recovered database. Report those missing IDs from the ledger.

## GitHub Actions and OIDC

**Prepare AWS IAM setup** generates the trust policy, provisioning permissions, workload boundary, and repository configuration. Use the IAM Console to add or reuse the GitHub identity provider and create the `aws-infra` role. Terraform creates the `aws-deploy` and `aws-game-day` roles. Each workflow signs in through OpenID Connect (OIDC) with its own temporary role. AWS checks the `sts.amazonaws.com` audience and the exact repository and environment subject. [Terraform role definitions](../infra/github.tf)

| Workflow | When it runs | AWS access |
| --- | --- | --- |
| **Validate AWS lab** | Pull requests, pushes to `main`, and manual runs | The jobs run tests and scan images with public build dependencies |
| **Prepare AWS IAM setup** | Manual run on `main` | The job creates policy and settings files from non-secret inputs |
| **Provision AWS lab** | Manual run on `main` | The `aws-infra` role prepares the state and secrets and runs Terraform plan, apply, or destroy |
| **Deploy AWS storefront and checkout** | Manual run on `main` | The `aws-deploy` role publishes the images and releases the ECS services |
| **AWS failover game day** | Manual run on `main` | The `aws-game-day` role exercises faults and captures recovery evidence. It also runs the Locust workload. |

Set up the three GitHub environments and copy `AWS_LAB_SETTINGS.json` from the preparation workflow into the `AWS_LAB_SETTINGS` repository variable. Provisioning checks public DNS, generates a synthetic checkout code in Secrets Manager, and publishes the lab settings to Parameter Store. Deploy and game day read both from AWS. Existing labs can continue using `LAB_CONFIG_JSON` and `LAB_WRITE_KEY` with `AWS_LAB_SETTINGS` unset. [Setup and workflow steps](aws-runbook.md)

## Build, scan, and release

1. GitHub Actions builds both Docker images and records their local image IDs and configuration digests.
2. A digest-pinned Trivy container scans the two local image archives for OS and dependency vulnerabilities. The scanner reads the exported images and uses a temporary vulnerability database cache. The script checks the report is for the expected image.
3. A high or critical finding with a published fix blocks release. The JSON reports include all severities and unfixed findings, and GitHub retains them as the **container-scans** artifact for 14 days. Both images must pass before the script writes `images.json`.
4. The deploy workflow configures AWS credentials through OIDC, then publishes the images identified in `images.json` to ECR in both Regions. ECS task definitions use the resulting ECR digests.
5. The release can run the checkout schema task in Virginia, then rolls out Oregon before Virginia. It confirms an order through each direct regional hostname and the shared shop URL.

The validation workflow starts the scanned containers with read-only filesystems and verifies checkout and a UUID replay with an in-memory store. Its PostgreSQL tests verify the same flow against the database. The deploy workflow checks its own release images again before AWS sign-in. The Terraform-managed ECR repositories also request scan-on-push for the published images. Results and coverage follow the AWS account's ECR scanning configuration. [Trivy image scanning](https://trivy.dev/docs/latest/target/container_image/) · [Amazon ECR scanning](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-scanning.html)

## Run a scan or diagnose a blocked release

Run this from the repository root with Docker and `jq` available.

```bash
tag="local-$(date -u +%Y%m%d%H%M%S)"
./scripts/build-and-scan-images.sh "$tag"
```

Open `evidence/container-scans/$tag/storefront.json` and `checkout.json`. In GitHub Actions, download **container-scans** from the workflow run. Use the finding's package, installed version, and fixed version to choose the base-image or dependency update. Rebuild and scan the new images before releasing. If Trivy fails before a report is written, check the step log for the scanner or vulnerability database error.

## Recovery and evidence

The [runbook](aws-runbook.md) covers AWS provisioning, the four game-day scenarios, how to reconcile UUID receipts, planned failback, and decommissioning. Use **120 seconds for browsing** and **300 seconds for checkout** as lab targets. Compare each target with the measured timestamps and show the acknowledged receipt count alongside the recovery time.
