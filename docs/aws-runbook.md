# Northline Supply on AWS

Deployment, failover, and recovery runbook | GitHub Actions

Set up GitHub’s AWS identity once in the AWS Console. Then use the repository’s **Actions** tab to plan and provision the two Regions, release the storefront, run the failover and load tests, and remove the lab.

## 1. Set up OIDC in the AWS Console

Use a dedicated AWS sandbox and a console identity that can create CloudFormation stacks and IAM roles. Find the ID of an existing public Route 53 hosted zone that your registrar or parent zone has delegated. Choose an unused subdomain such as `shop.example.com`. The lab also uses `east.shop.example.com` and `west.shop.example.com`.

1. In **IAM → Identity providers**, look for `token.actions.githubusercontent.com`. If it exists, add the `sts.amazonaws.com` audience if needed and use **reuse** for `OidcProviderMode`. If the provider is absent, use **create**.
2. Download the CloudFormation template. In **CloudFormation** in **US East (N. Virginia)**, choose **Create stack → With new resources (standard)**. Upload the downloaded template and continue. [Download the bootstrap template](https://raw.githubusercontent.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/main/infra/oidc-bootstrap.yml)
3. Name the stack `northline-github-oidc`. Enter your hosted-zone ID and shop hostname, and choose the provider mode from step 1. Keep the repository subject default for this repository. The default lab prefix is `northline-aws` and the Aurora PostgreSQL version is `16.12`. A fork needs its own exact OIDC repository subject. [GitHub OIDC subjects](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims)
4. Review the named IAM resources, acknowledge the IAM capability, and create the stack. When the stack reaches **CREATE_COMPLETE**, open **Outputs** and copy **GitHubVariableValue**. It contains the provisioning role ARN and non-secret lab settings.

The provider validates GitHub’s OIDC tokens. The provisioning role trusts this repository’s `aws-infra` environment and can manage the lab’s services in Virginia and Oregon. The stack also creates a permissions boundary for the roles Terraform creates later. [GitHub OIDC with AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)

<!-- pagebreak -->

## 2. Configure the GitHub repository

1. Open the repository’s **Settings → Environments**. Create `aws-infra`, `aws-deploy`, and `aws-game-day`. In each environment, under **Deployment branches and tags**, choose **Selected branches and tags** and add `main` as an allowed branch.
2. Open **Settings → Secrets and variables → Actions → Variables**. Choose **New repository variable** and name it `AWS_LAB_SETTINGS`. Paste the whole **GitHubVariableValue** from CloudFormation as its value and save.

After this setup, each workflow signs in through its own role. GitHub exchanges an OIDC token for temporary AWS credentials. The copy-and-paste value is the settings JSON from the stack output.

- **aws-infra** runs Terraform and prepares the state bucket and Secrets Manager values.
- **aws-deploy** pushes the scanned images to ECR, releases the ECS services, and verifies orders.
- **aws-game-day** runs the controlled faults, records recovery evidence, and runs the load test.

Terraform creates the two application workflow roles. It publishes their non-secret lab settings in Systems Manager Parameter Store. The workflows retrieve the generated checkout code from Secrets Manager. The role ARN, hosted-zone ID, and hostname come from the same settings JSON. [GitHub deployment environments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)

<!-- pagebreak -->

## 3. Provision, release, and verify

1. Open **Actions → Validate AWS lab** for the `main` commit. Confirm **validation** and **container-scan** passed. The container job places a test order through the built images and checks its UUID replay.
2. Open **Provision AWS lab → Run workflow** on `main`. Choose **plan** and review the Terraform plan in the job log. On the first run, the workflow initializes the private, encrypted S3 state bucket and generates the database and checkout secrets. The plan previews the workload changes and checks the selected Aurora version in both Regions.
3. Run **Provision AWS lab** again with **apply** when ready. The job creates a fresh plan and applies it. AWS creates the load balancers, DNS records, networks, Aurora clusters, and empty ECS services. Review the plan for running charges before applying. [AWS Pricing Calculator](https://calculator.aws/)
4. Run **Deploy AWS storefront and checkout** from `main` with **Initialize or migrate the PostgreSQL schema** selected. The workflow builds and scans both release images with Trivy. After they pass, it signs in through OIDC, pushes to ECR in both Regions, initializes the schema, then rolls out Oregon before Virginia.
5. Read the deploy job’s three receipts. Look for one from each direct regional URL and one from the shared URL in Virginia. These prove the two application deployments can reach the writer. Check the shared URL in your browser before starting a drill.

The **Artifacts** section contains **container-scans-1** for the first run attempt. The archive has reports for the storefront and checkout images, plus `images.json` when both scans pass. A high or critical vulnerability with a published fix stops the release before AWS sign-in.

To place a browser order for the recording, open Secrets Manager in N. Virginia and retrieve the value of `northline-aws/checkout-code`, using your prefix if you changed it. Enter it in the storefront’s lab code field. The workflows read the code directly from AWS. Keep the secret value out of the recording.

<!-- pagebreak -->

## 4. Run the application and switchover drills

Choose **Actions → AWS failover game day → Run workflow** on `main`. Select one scenario at a time. Start with the writer in Virginia, the shared URL serving from Virginia, and both regional URLs able to place a test order. Start with **single-task**, then move on to the regional tests.

### One failed checkout task

Choose **single-task**. The workflow stops one Virginia checkout task. ECS starts a replacement and the internal load balancer can keep routing to healthy tasks in Virginia. Find the stopped and replacement task identifiers in the run artifact. Confirm a receipt from Virginia.

### Unavailable regional checkout path

Choose **regional-checkout**. The Virginia internal load balancer returns a temporary HTTP 503. When the regional health probe fails, Route 53 can return Oregon for new DNS lookups. Oregon’s checkout API can still reach the Virginia writer. Capture the same public URL, the Oregon Region field, and the first new Oregon receipt. Existing connections and cached DNS answers can delay the switch for some shoppers.

### Planned Aurora writer switchover

Choose **planned-writer**. Aurora synchronizes the secondary and moves the writer to Oregon. The public shop remains in Virginia. Verify that checkout reconnects to the global writer endpoint, confirms a new order, and reads earlier receipts. The drill switches the writer back after collecting evidence. [Aurora switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)

<!-- pagebreak -->

## 5. Exercise automatic recovery to Oregon

Use the sandbox and its synthetic orders. An Aurora failover can lose recent acknowledged writes that have yet to replicate. In **AWS failover game day**, choose **full-region** and select **Allow the full-region drill to force-promote the synthetic database**.

1. The script makes Virginia’s public listener return HTTP 503 and adds a temporary rule denying TCP 5432 to the lab’s Virginia database subnets. These faults isolate the storefront and database client path. The Aurora storage layer can continue replicating during the simulation.
2. Route 53 starts returning Oregon while its regional health checks pass. The Oregon storefront can serve the catalog while checkout waits on the writer.
3. A Lambda observer in Oregon checks the two Virginia paths, Oregon’s storefront and database reachability, and whether the Oregon cluster is eligible for promotion. Two qualifying one-minute CloudWatch datapoints trigger the ARC Region switch plan. Missing observations do not count toward promotion.
4. Watch **PromoteWestWriter**. After Aurora promotes Oregon, both APIs can reconnect through the same writer endpoint. Verify the new Oregon receipt and the checkout replay in the workflow artifact. [ARC alarm triggers](https://docs.aws.amazon.com/r53recovery/latest/dg/working-with-rs-triggers.html) · [Aurora execution block](https://docs.aws.amazon.com/r53recovery/latest/dg/aurora-global-database-block.html)

The workflow removes the Virginia database network fault, waits for both clusters to be ready, switches the writer back through ARC, and restores Virginia’s public listener. DNS returns to Virginia as health checks pass. Allow at least five minutes and confirm the alarm is back to **OK** before another automatic failover exercise.

If a run is interrupted, wait for any ARC operation to settle. Then run **AWS failover game day → restore** and verify that the shared URL and Aurora writer are both back in Virginia.

<!-- pagebreak -->

## 6. Measure recovery and capacity

In the successful or interrupted game-day run, download the **northline** scenario artifact. Keep the same run’s evidence with your recording.

- **checkout.jsonl** captures DNS answers, serving Region, responding task, and the observer’s confirmed order IDs.
- **result.json** measures from fault injection to the first catalog response and first qualifying new order in the expected Region. For writer drills, an order counts only after the new writer has been observed.
- **receipt-after.json** contains a new order and a successful replay of the same UUID.
- **reconciliation.json** reports recovered, missing, and unknown receipts. Look up unknown IDs again before treating them as lost. Record missing IDs and compare the acknowledgement times with the Aurora replication-lag chart.
- **arc-west.json** and **database-after.json** show the ARC execution and the actual Aurora writer for the full-region drill.

Compare the observed times with **120 seconds for browsing** and **300 seconds for checkout**. If all recorded receipts were found, report that result for this run. A simulated network fault can leave the underlying database replication running.

### Test a burst of shopping traffic

After restoring the healthy baseline, choose **AWS failover game day → load-test**. Locust sends a mix of catalog requests and test orders from the runner, with 20 users ramping up at three per second for three minutes. Download `locust.html` and the CSV files from the run. Compare request rate, checkout success, and p95 latency with the ECS task count and CPU in CloudWatch. Synthetic stock can sell out if you repeat the test.

<!-- pagebreak -->

## 7. Remove the lab from GitHub Actions

1. Save the Actions artifacts you want to keep. End any load test and confirm that Virginia is the Aurora writer. If a drill was interrupted, run **restore** after ARC settles. If you stopped before deploying the storefront, check the writer in the RDS console.
2. Run **Provision AWS lab** on `main` with **destroy**. Select **Confirm removal of the synthetic lab workload**. The workflow plans and removes the lab’s resources, including its ECS services, ECR images, DNS records, and Aurora clusters. The disposable database skips final snapshots.
3. Check the workflow result. In the AWS Console, confirm that both Regions have no lab ALBs, NAT gateways, Aurora clusters, or ECS services. Check ARC for the lab plan.

Terraform keeps the CloudFormation identity stack, versioned S3 state bucket, and bootstrap secrets available for future runs. The existing Route 53 hosted zone stays in place. Registered ECS task-definition revisions can remain after their services are removed. Deregister unused revisions in the ECS console if you want to remove that metadata.

### Remove the bootstrap resources when finished

- In Secrets Manager in N. Virginia, remove the Oregon replica of the lab’s **db-runtime** secret, then schedule deletion of **db-runtime**, **db-admin**, and **checkout-code**. Keep secrets while you still plan to use the lab. [Delete a Secrets Manager replica](https://docs.aws.amazon.com/secretsmanager/latest/userguide/manage_delete-secret.html)
- If you have finished using the versioned state, empty and delete the specific **prefix-account-tfstate** bucket in S3. Keep it if you need its recovery history.
- Delete the **northline-github-oidc** CloudFormation stack after the workload roles have been removed. The account-level GitHub provider is retained for reuse.

<!-- pagebreak -->

## Troubleshooting

**GitHub cannot assume the provisioning role.** Compare the copied settings with CloudFormation’s outputs, confirm the run is on `main` in `aws-infra`, and check the exact repository subject and `sts.amazonaws.com` audience in IAM.

**Deploy or game day cannot read settings.** Wait for a successful **Provision AWS lab → apply**. In Systems Manager in N. Virginia, look for the lab’s **lab-config** parameter. Confirm the workflow environment matches its role and the repository variable points to the same account and prefix.

**ACM is stuck in Pending validation.** Confirm that public DNS delegates the hosted zone correctly and resolves the generated validation CNAME records. Recheck the zone and chosen subdomain before retrying. [ACM DNS validation](https://docs.aws.amazon.com/acm/latest/userguide/dns-validation.html)

**A scan blocked the release.** Download the **container-scans** artifact for that attempt and check the affected package and fixed version. Update the dependency or base image and run the release again.

**Checkout is unavailable in both Regions.** Check the status panel, Aurora writer location, and the schema task result. Confirm the private route and TLS connection to the writer. Allow existing connections to refresh after promotion.

**The full drill never promotes.** Check the Oregon probe logs, the `EastOutageWithWestReady` metric, and the ARC plan’s execution history. Aurora stays in Virginia during the regional checkout-only drill.

**You already provisioned with the earlier runbook.** Use the original prefix, hosted-zone ID, and hostname when adopting the Console stack and choose **reuse** for the provider. Apply the infrastructure and release the app to activate the AWS-generated checkout code. If the old Terraform state owns the account OIDC provider, the workflow preserves the provider and removes it from workload state. The existing deployment and game-day workflows can also continue using the previous `LAB_CONFIG_JSON` and `LAB_WRITE_KEY` settings while `AWS_LAB_SETTINGS` is unset.
