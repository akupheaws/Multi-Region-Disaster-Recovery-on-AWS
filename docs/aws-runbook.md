# Northline Supply on AWS

Deployment, failover, and recovery runbook

Use this runbook to deploy the Black Friday storefront to N. Virginia and Oregon, exercise failure from an external client, return the Aurora writer to Virginia, and remove the lab. Run shell commands from the project root in Bash.

## 1. Prepare the account, repository, and DNS

- Use a sandbox AWS account and an AWS CLI v2 profile authorized to provision the lab. Install Terraform 1.11 or newer, Node.js 22 or newer, Python 3, GitHub CLI, `jq`, `rg`, OpenSSL, and `dig`. Sign in to GitHub CLI with access to your repository. The local build, scan, and release commands use Docker.
- Create an empty GitHub repository for this project with `main` as its default branch. Push the source, including `.github/workflows` and the Terraform lockfile. The AWS roles are tied to this repository and two GitHub environments.
- Use a public Route 53 hosted zone delegated from your registrar or parent zone. Pick an unused subdomain for the shop, such as `shop.example.com`. Terraform also creates `east.shop.example.com` and `west.shop.example.com` and requests ACM certificates in both AWS Regions. Use the real domain everywhere you see this example. [ACM DNS validation](https://docs.aws.amazon.com/acm/latest/userguide/dns-validation.html)

```bash
export AWS_PROFILE=your-sandbox-profile
export LAB_ACCOUNT_ID=123456789012
export LAB_PREFIX=northline-aws
aws --region us-east-1 sts get-caller-identity
cp infra/terraform.tfvars.example infra/terraform.tfvars
```

Run service checks before provisioning. Select the same Aurora PostgreSQL 16 version in both Regions and use it in `terraform.tfvars`. The values in the example file are starting inputs for your account.

```bash
./scripts/preflight.sh "$LAB_ACCOUNT_ID" 16.12
```

The check verifies the selected engine version and Serverless v2 availability. Review Fargate On-Demand vCPU quota in each Region, allowing room for running and replacement tasks. The default lab uses two public and two internal ALBs total, two NAT gateways per Region, two Aurora instances per Region, and one ARC Region switch plan. Plan the recording window and cleanup around the running charges. [AWS Pricing Calculator](https://calculator.aws/)

<!-- pagebreak -->

## 2. Configure Terraform and credentials

Populate `infra/terraform.tfvars` with the sandbox account, prefix, hosted-zone ID, real shop hostname, matched Aurora version, and checkout digest. Use an AWS profile with access to the same account.

For a new GitHub repository, use its immutable repository subject. Run this after your repository exists and copy the result into `github_repository_subject`. Use the legacy `OWNER/REPO` form only if your repository still emits it. [GitHub OIDC subject formats](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims)

```bash
gh api repos/OWNER/REPO --jq \
  '.owner.login+"@"+(.owner.id|tostring)+"/"+.name+"@"+(.id|tostring)'
aws iam list-open-id-connect-providers \
  --query "OpenIDConnectProviderList[?contains(Arn,'token.actions.githubusercontent.com')].Arn"
```

If the provider exists, keep `create_github_oidc_provider = false` and confirm its audience includes `sts.amazonaws.com`. If the sandbox needs its own provider, set the variable to true. That makes the provider part of the Terraform lifecycle for this lab.

Generate a checkout code and keep it in a password manager. Put only the printed hash in `write_access_sha256`. The lab accepts the code for placing test orders and reading receipts.

```bash
export LAB_WRITE_KEY=$(openssl rand -hex 24)
printf '%s' "$LAB_WRITE_KEY" | openssl dgst -sha256
```

Bootstrap the S3 state bucket and the database secrets. The runtime credential replicates to Oregon. The administrative credential stays in Virginia and is passed into Terraform ephemerally through the database write-only argument.

```bash
./scripts/bootstrap-aws.sh "$LAB_ACCOUNT_ID" "$LAB_PREFIX"
./scripts/package-probe.sh
terraform -chdir=infra init -backend-config=backend.hcl
./scripts/tf.sh plan -out=provision.tfplan
./scripts/tf.sh apply provision.tfplan
```

Review the saved plan before applying. The Terraform deployment creates the load balancers, DNS records, private networks, Aurora, and empty ECS services. This may take several minutes. Apply retries use the same backend and the same generated credentials. Use `./scripts/tf.sh` for live plans and applies so Terraform can read the administrative secret for that invocation.

<!-- pagebreak -->

## 3. Release and verify both Regions

In GitHub, create the environments `aws-deploy` and `aws-game-day`. Restrict both to the `main` branch. Configure required reviewers if supported by your repository plan. Add the same checkout code as the `LAB_WRITE_KEY` secret in both environments. The role and region configuration below is a repository variable.

```bash
terraform -chdir=infra output -json lab | jq -c . | gh variable set LAB_CONFIG_JSON
```

1. In **Actions**, open **Validate AWS lab** for the commit on `main` you want to release. Confirm both jobs passed. The **container-scan** job scans both images, starts them with read-only filesystems, and confirms that retrying a checkout UUID returns the same test receipt.
2. Run **Deploy AWS storefront and checkout** from `main` with **Initialize or migrate the PostgreSQL schema** selected. The workflow builds both release images and scans them with Trivy. Then it assumes a short-lived AWS role through OIDC, pushes the scanned images to both ECR Regions, runs the schema task, and rolls out Oregon before Virginia. ECS deployment failures surface even if the service rolls back successfully.
3. Check the three verification records in the deployment job. There should be a receipt from each direct regional hostname and one from the shared shop URL in Virginia. After a release, each service starts with at least two tasks and can scale to six.

Download **container-scans-1** from the workflow run's **Artifacts** section. The suffix matches the run attempt. The archive includes `storefront.json`, `checkout.json`, and `images.json` when both scans pass. A high or critical finding with a published fix blocks release before AWS sign-in. [Project guide](https://github.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/blob/main/docs/project-guide.md#build-scan-and-release)

If you prefer to deploy from your shell, an AWS principal with the deployment permissions can run `./scripts/deploy.sh` with `LAB_WRITE_KEY` exported and Docker running.

```bash
lab=$(terraform -chdir=infra output -json lab)
shop=$(jq -r .url <<<"$lab")
east=$(jq -r .regions.east.url <<<"$lab")
west=$(jq -r .regions.west.url <<<"$lab")
curl -fsS "$east/api/status" | jq .
curl -fsS "$west/api/status" | jq .
curl -fsS "$shop/api/status" | jq .
dig +short CNAME "${shop#https://}"
```

Both direct responses should show `regionalApi` and `checkoutReady` as true. The shared hostname should return `us-east-1`. View the lab's CloudWatch dashboard and verify the Region switch plan evaluation is clear before recording.

<!-- pagebreak -->

## 4. Run the failover exercises

Start each exercise from a healthy Virginia writer, two verified application Regions, and a shared URL answering in Virginia. Run **AWS failover game day** from GitHub Actions, or run the corresponding command below with the lab code exported. The GitHub runner provides an external observer. Keep live changes and game days serialized.

### Single-task failure

```bash
./scripts/game-day.sh single-task
```

The script stops one Virginia checkout task. Look for a replacement task ARN in the artifact and a confirmed order in Virginia. The internal ALB and ECS handle recovery within the Region.

### Regional checkout failure

```bash
./scripts/game-day.sh regional-checkout
```

The Virginia internal ALB returns a temporary 503. Route 53 sees the failed regional readiness probe and starts answering with Oregon while Virginia remains the database writer. Capture the same shop URL, the Oregon region field, and a new Oregon receipt. Fresh DNS queries and established connections can change at different times.

### Planned writer switch

```bash
./scripts/game-day.sh planned-writer
```

Aurora catches up the secondary and moves the writer to Oregon. The public shop remains in Virginia. Confirm that the Virginia checkout API reconnects to the stable Aurora writer hostname, places a new order, and reads earlier receipts. The script switches the writer back after gathering evidence. [Aurora switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)

<!-- pagebreak -->

## 5. Exercise automatic database recovery

This drill can lose recent acknowledged test orders. Use the lab's synthetic inventory and receipts. In Actions choose **full-region** and enable **Allow the full-region drill to force-promote the synthetic database**. For a local run use the explicit flag.

```bash
./scripts/game-day.sh full-region --allow-data-loss
```

1. The script makes Virginia's public listener return 503 and adds a temporary deny rule on TCP 5432 to this lab's Virginia database subnets. The fault isolates the application and database client path. AWS infrastructure and Aurora replication may continue operating during the simulation.
2. Route 53 sends new DNS lookups to Oregon. The storefront can serve the bundled catalog while checkout reconnects.
3. A Lambda observer in Oregon verifies that Virginia's storefront and database path both fail, that Oregon's storefront and replica are reachable, and that Virginia is still the current writer. Two qualifying one-minute CloudWatch datapoints trigger the ARC plan. Missing observations do not count toward promotion. Watch the **PromoteWestWriter** step.
4. After Aurora promotes Oregon, the API reconnects through the same writer endpoint. Confirm a new order and replay its ID to check that it returns the same receipt. The drill exports the ARC execution and reconciles acknowledged order IDs against the new writer. [ARC alarm triggers](https://docs.aws.amazon.com/r53recovery/latest/dg/working-with-rs-triggers.html) · [Aurora execution block](https://docs.aws.amazon.com/r53recovery/latest/dg/aurora-global-database-block.html)

Wait five minutes between automatic activations and check that the alarm is back to OK before repeating the full drill.

The normal return opens the Virginia database path, waits for both clusters to be ready, performs a planned writer switchover through ARC, then restores the Virginia listener. The shop's DNS preference returns to Virginia after it passes health checks.

If a run is interrupted, check both listeners, the Virginia database ACL, and the ARC execution. When ARC has settled, use the **restore** scenario or run `./scripts/game-day.sh restore`. The restore command removes the lab's fault settings and verifies the shared URL in Virginia.

<!-- pagebreak -->

## 6. Measure recovery and capacity

Download the workflow artifact or open the local `evidence` directory. Run one drill at a time and keep its evidence with the recorded footage.

- **checkout.jsonl** records DNS answers, serving Region, responding task, and accepted order IDs from the external observer.
- **result.json** records time from fault injection to the first successful catalog in the expected Region and the first observed new order there. For writer drills, the checkout measurement starts at fault injection and counts a qualifying order only after the new writer has been observed.
- **reconciliation.json** reports recovered, missing, and unknown receipts. An unknown lookup indicates a test or availability error and needs a repeat lookup. A missing acknowledgment gives a concrete data-loss observation.
- **arc-west.json** and **database-after.json** identify the completed recovery execution and actual Aurora writer.

Target **120 seconds for browsing** and **300 seconds for a new confirmed checkout**. Compare the observed numbers against the targets. In the recording, say “no acknowledged orders were missing in this run” only when the ledger supports it. For a forced failover, pair the receipt count with the replica lag near the fault. A planned switch and a fault that leaves replication running can both show zero observed loss.

To rehearse the traffic surge, run Locust from a trusted machine with the checkout code exported. Use the shared URL and compare p95 latency, checkout success, and ECS task counts. Increase load only after establishing a baseline. Fixed synthetic stock can eventually sell out.

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install locust
TARGET_HOST="$shop" locust -f load/locustfile.py --headless \
  --users 20 --spawn-rate 3 --run-time 3m --csv northline
```

<!-- pagebreak -->

## 7. Restore and decommission

1. Save the run artifacts and any Locust reports. End the load generator and confirm Virginia is the writer. Ensure the game-day workflow has finished and the shop returns to its baseline.
2. Review and apply a destroy plan. This removes the lab resources in the workload state, including its DNS records, ECS services, database clusters, and images. The disposable database configuration skips final snapshots.
3. Keep the state bucket while you verify cleanup. The separate bootstrap resources remain until you remove them deliberately.

```bash
./scripts/game-day.sh restore
./scripts/tf.sh plan -destroy -out=decommission.tfplan
./scripts/tf.sh apply decommission.tfplan
terraform -chdir=infra state list
```

If you stopped before the first release, verify the Aurora writer in RDS and start with the destroy plan.

Verify the Terraform state is empty. Check both Regions for the lab's Aurora clusters, ALBs, NAT gateways, Elastic IPs, and ECS services. Check ARC for the lab plan. ECR repositories in the destroy plan delete their images. ECS release task definitions are registered by the release script outside Terraform; deregister their unused revisions in both Regions if you want to remove the release metadata.

For permanent cleanup, remove the Oregon replica from the Virginia runtime secret, then schedule deletion of the two Virginia secrets. Preserve the state bucket while you need your versioned recovery history. The preexisting hosted zone and a reused account-level GitHub provider are outside the workload state.

```bash
aws --region us-east-1 secretsmanager remove-regions-from-replication \
  --secret-id "$LAB_PREFIX/db-runtime" --remove-replica-regions us-west-2
aws --region us-east-1 secretsmanager delete-secret \
  --secret-id "$LAB_PREFIX/db-runtime" --recovery-window-in-days 7
aws --region us-east-1 secretsmanager delete-secret \
  --secret-id "$LAB_PREFIX/db-admin" --recovery-window-in-days 7
```

<!-- pagebreak -->

## Troubleshooting checkpoints

**ACM is stuck in Pending validation.** Confirm that public DNS delegates the hosted zone correctly and resolves the generated validation CNAMEs. If the name is already used, choose a dedicated shop subdomain and review the plan again. [ACM troubleshooting](https://docs.aws.amazon.com/acm/latest/userguide/troubleshooting-DNS-validation.html)

**GitHub cannot assume the role.** Confirm the workflow ran from `main`, the environment name matches the role's exact OIDC subject, the account matches `LAB_CONFIG_JSON`, and the subject includes immutable IDs for a new repository. [GitHub OIDC for AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)

**A scan blocked the release.** Open the **container-scans** artifact for that run attempt and check the package and fixed version. Update the affected dependency or base image, then run the release again. If the report is missing, check the build and scan step for its error.

**A Fargate deployment never stabilizes.** In the failing Region inspect ECS service events and task stopped reasons. Check Fargate quota, image architecture, the ECR digest, subnet egress, and the execution role's local secret and log group permissions. [ECS load balancer troubleshooting](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/troubleshoot-service-load-balancers.html)

**Both stores browse and checkout is unavailable.** Check `/api/status` and the global cluster's writer. Review the bootstrap task's exit code and logs, then verify the selected writer's TLS connection and that both private networks can reach it on port 5432. After promotion, allow time for the database writer DNS and old connections to update.

**The full drill never promotes.** Check the Oregon probe's CloudWatch logs and the `EastOutageWithWestReady` metric. Confirm the alarm transitioned to ALARM after arming the trigger, and inspect the ARC plan evaluation and execution history. A healthy Virginia writer path during the checkout-only drill is expected to leave Aurora in Virginia.
