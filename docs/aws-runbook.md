# Northline Supply on AWS

Deployment, failover, and recovery runbook | GitHub Actions

Delegate the shop hostname and set up GitHub’s AWS identity once. Then use **Actions** to provision both Regions, release the storefront, run the failover and load tests, and remove the lab.

## 1. Delegate shop.akuphecloud.com

Use the AWS sandbox account for the lab. This project uses **shop.akuphecloud.com** for shoppers and **east.shop.akuphecloud.com** and **west.shop.akuphecloud.com** for the two regional probes. The domain is registered with Namecheap and uses Vercel’s nameservers.

1. In **Route 53 → Hosted zones**, create a **Public hosted zone** named `shop.akuphecloud.com`. Copy its hosted-zone ID and the four values in the **NS** record. Use the existing zone if you already created it. [Route 53 subdomain delegation](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/CreatingNewSubdomain.html)
2. In the **Vercel** team dashboard, open **Domains → akuphecloud.com → DNS Records**. Review records and project assignments for `shop` first. The public name currently answers with Vercel addresses, so confirm any existing site can be cut over to the lab before delegating it.
3. Add four **NS** records with **Name** `shop`, one for each Route 53 nameserver. Use the name server hostnames as their **Value**. [Vercel DNS record setup](https://vercel.com/docs/domains/managing-dns-records)

The provisioning workflow verifies public delegation before Terraform runs. Terraform adds the HTTPS certificate validation records, the regional hostnames, and primary and secondary ALB aliases for the shop. [Route 53 failover aliases](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-values-failover-alias.html)

<!-- pagebreak -->

## 2. Set up IAM in the AWS Console

Use a sandbox identity that can manage IAM identity providers, roles, and policies. The only role you create by hand is the provisioning role.

1. In GitHub, run **Actions → Prepare AWS IAM setup** from `main`. Enter your 12-digit AWS account ID and the hosted-zone ID. Keep the storefront hostname `shop.akuphecloud.com` and prefix `northline-aws` for this lab. Download **northline-iam-setup** from the run’s **Artifacts** section. The JSON files use your account, domain, and repository identity. [GitHub OIDC subjects](https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims)
2. In **IAM → Identity providers**, add an **OpenID Connect** provider with URL `https://token.actions.githubusercontent.com` and audience `sts.amazonaws.com`. If it exists, open it and add the audience only if needed. [IAM OIDC provider setup](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html)
3. In **IAM → Policies → Create policy**, open the **JSON** editor and paste `workload-boundary.json`. Name the policy `northline-aws-workload-boundary`. Terraform attaches this policy as a permissions boundary to the roles it creates.
4. In **IAM → Roles → Create role**, select **Custom trust policy** and paste `provision-role-trust.json`. Continue through **Add permissions** to give the role the name `northline-aws-github-infra`. Use the names shown in the workflow summary if you changed the prefix. [IAM role setup](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_create_for-custom.html)
5. Open that role. Under **Permissions → Add permissions → Create inline policy**, choose **JSON** and paste `provision-role-permissions.json`. Name it `provision-northline-sandbox`. In the role’s **Summary**, choose **Edit** and set **Maximum session duration** to **2 hours**. [IAM session settings](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_update-role-settings.html)

<!-- pagebreak -->

## 3. Configure the GitHub repository

1. Open the repository’s **Settings → Environments**. Create `aws-infra`, `aws-deploy`, and `aws-game-day`. In each environment, under **Deployment branches and tags**, choose **Selected branches and tags** and add `main` as an allowed branch.
2. Open **Settings → Secrets and variables → Actions → Variables**. Choose **New repository variable** and name it `AWS_LAB_SETTINGS`. Paste the contents of `AWS_LAB_SETTINGS.json` from **northline-iam-setup** and save.

Each workflow signs in through its own role. GitHub exchanges an OIDC token for temporary AWS credentials. The JSON contains the provisioning role ARN and lab configuration.

- **aws-infra** runs Terraform and prepares the state bucket and Secrets Manager values.
- **aws-deploy** pushes the scanned images to ECR, releases the ECS services, and verifies orders.
- **aws-game-day** runs the controlled faults, records recovery evidence, and runs the load test.

Terraform creates the two application workflow roles. It publishes their non-secret lab settings in Systems Manager Parameter Store. The workflows retrieve the generated checkout code from Secrets Manager. The role ARN, hosted-zone ID, and hostname come from the same settings JSON. [GitHub deployment environments](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments)

<!-- pagebreak -->

## 4. Provision, release, and verify

1. Open **Actions → Validate AWS lab** for the `main` commit. Confirm **validation** and **container-scan** passed. The container job places a test order through the built images and checks its UUID replay.
2. Open **Provision AWS lab → Run workflow** on `main`. Choose **plan**. The workflow checks the public DNS delegation and Aurora version in both Regions. On the first run, it initializes the private, encrypted S3 state bucket and generates the database and checkout secrets. Review the Terraform plan in the job log.
3. Run **Provision AWS lab** again with **apply** when ready. The job creates a fresh plan and applies it. AWS creates the load balancers, DNS records, networks, Aurora clusters, and empty ECS services. Review the plan for running charges before applying. [AWS Pricing Calculator](https://calculator.aws/)
4. Run **Deploy AWS storefront and checkout** from `main` with **Initialize or migrate the PostgreSQL schema** selected. The workflow builds and scans both release images with Trivy. After they pass, it signs in through OIDC, pushes to ECR in both Regions, initializes the schema, then rolls out Oregon before Virginia.
5. Read the deploy job’s three receipts. Look for one from each direct regional URL and one from the shared URL in Virginia. These prove the two application deployments can reach the writer. Check the shared URL in your browser before starting a drill.

The **Artifacts** section contains **container-scans-1** for the first run attempt. The archive has reports for the storefront and checkout images, plus `images.json` when both scans pass. A high or critical vulnerability with a published fix stops the release before AWS sign-in.

To place a browser order for the recording, open Secrets Manager in N. Virginia and retrieve the value of `northline-aws/checkout-code`, using your prefix if you changed it. Enter it in the storefront’s lab code field. The workflows read the code directly from AWS. Keep the secret value out of the recording.

<!-- pagebreak -->

## 5. Run the application and switchover drills

Choose **Actions → AWS failover game day → Run workflow** on `main`. Select one scenario at a time. Start with the writer in Virginia, the shared URL serving from Virginia, and both regional URLs able to place a test order. Start with **single-task**, then move on to the regional tests.

### One failed checkout task

Choose **single-task**. The workflow stops one Virginia checkout task. ECS starts a replacement and the internal load balancer can keep routing to healthy tasks in Virginia. Find the stopped and replacement task identifiers in the run artifact. Confirm a receipt from Virginia.

### Unavailable regional checkout path

Choose **regional-checkout**. The Virginia internal load balancer returns a temporary HTTP 503. When the regional health probe fails, Route 53 can return Oregon for new DNS lookups. Oregon’s checkout API can still reach the Virginia writer. Capture the same public URL, the Oregon Region field, and the first new Oregon receipt. Existing connections and cached DNS answers can delay the switch for some shoppers.

### Planned Aurora writer switchover

Choose **planned-writer**. Aurora synchronizes the secondary and moves the writer to Oregon. The public shop remains in Virginia. Verify that checkout reconnects to the global writer endpoint, confirms a new order, and reads earlier receipts. The drill switches the writer back after collecting evidence. [Aurora switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)

<!-- pagebreak -->

## 6. Exercise automatic recovery to Oregon

Use the sandbox and its synthetic orders. An Aurora failover can lose recent acknowledged writes that have yet to replicate. In **AWS failover game day**, choose **full-region** and select **Allow the full-region drill to force-promote the synthetic database**.

1. The script makes Virginia’s public listener return HTTP 503 and adds a temporary rule denying TCP 5432 to the lab’s Virginia database subnets. These faults isolate the storefront and database client path. The Aurora storage layer can continue replicating during the simulation.
2. Route 53 starts returning Oregon while its regional health checks pass. The Oregon storefront can serve the catalog while checkout waits on the writer.
3. A Lambda observer in Oregon checks the two Virginia paths, Oregon’s storefront and database reachability, and whether the Oregon cluster is eligible for promotion. Two qualifying one-minute CloudWatch datapoints trigger the ARC Region switch plan. Missing observations do not count toward promotion.
4. Watch **PromoteWestWriter**. After Aurora promotes Oregon, both APIs can reconnect through the same writer endpoint. Verify the new Oregon receipt and the checkout replay in the workflow artifact. [ARC alarm triggers](https://docs.aws.amazon.com/r53recovery/latest/dg/working-with-rs-triggers.html) · [Aurora execution block](https://docs.aws.amazon.com/r53recovery/latest/dg/aurora-global-database-block.html)

The workflow removes the Virginia database network fault, waits for both clusters to be ready, switches the writer back through ARC, and restores Virginia’s public listener. DNS returns to Virginia as health checks pass. Allow at least five minutes and confirm the alarm is back to **OK** before another automatic failover exercise.

If a run is interrupted, wait for any ARC operation to settle. Then run **AWS failover game day → restore** and verify that the shared URL and Aurora writer are both back in Virginia.

<!-- pagebreak -->

## 7. Measure recovery and capacity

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

## 8. Remove the lab from GitHub Actions

1. Save the Actions artifacts you want to keep. End any load test and confirm that Virginia is the Aurora writer. If a drill was interrupted, run **restore** after ARC settles. If you stopped before deploying the storefront, check the writer in the RDS console.
2. Run **Provision AWS lab** on `main` with **destroy**. Select **Confirm removal of the synthetic lab workload**. The workflow plans and removes the lab’s resources, including its ECS services, ECR images, DNS records, and Aurora clusters. The disposable database skips final snapshots.
3. Check the workflow result. In the AWS Console, confirm that both Regions have no lab ALBs, NAT gateways, Aurora clusters, or ECS services. Check ARC for the lab plan.

The initial IAM setup, versioned S3 state bucket, bootstrap secrets, and delegated public hosted zone are available for a future run. Deregister unused ECS task-definition revisions in the ECS console if you want to remove that metadata.

### Remove the bootstrap resources when finished

- In Secrets Manager in N. Virginia, remove the Oregon replica of the lab’s **db-runtime** secret, then schedule deletion of **db-runtime**, **db-admin**, and **checkout-code**. Keep secrets while you still plan to use the lab. [Delete a Secrets Manager replica](https://docs.aws.amazon.com/secretsmanager/latest/userguide/manage_delete-secret.html)
- If you have finished using the versioned state, empty and delete the specific **prefix-account-tfstate** bucket in S3. Keep it if you need its recovery history.
- To retire the shop hostname, remove its delegation records from the parent DNS zone and delete the lab’s public hosted zone. Delete the manual provisioning role and boundary after the workload roles are gone. The account’s GitHub OIDC provider can serve other projects.

<!-- pagebreak -->

## Troubleshooting

**GitHub cannot assume the provisioning role.** Compare `AWS_LAB_SETTINGS` with the IAM setup artifact, confirm the run is on `main` in `aws-infra`, and check the exact repository subject, `sts.amazonaws.com` audience, and two-hour role session limit in IAM.

**Deploy or game day cannot read settings.** Wait for a successful **Provision AWS lab → apply**. In Systems Manager in N. Virginia, look for the lab’s **lab-config** parameter. Confirm the workflow environment matches its role and the repository variable points to the same account and prefix.

**ACM is stuck in Pending validation.** Confirm that public DNS delegates the hosted zone correctly and resolves the generated validation CNAME records. Recheck the zone and chosen subdomain before retrying. [ACM DNS validation](https://docs.aws.amazon.com/acm/latest/userguide/dns-validation.html)

**A scan blocked the release.** Download the **container-scans** artifact for that attempt and check the affected package and fixed version. Update the dependency or base image and run the release again.

**Checkout is unavailable in both Regions.** Check the status panel, Aurora writer location, and the schema task result. Confirm the private route and TLS connection to the writer. Allow existing connections to refresh after promotion.

**The full drill never promotes.** Check the Oregon probe logs, the `EastOutageWithWestReady` metric, and the ARC plan’s execution history. Aurora stays in Virginia during the regional checkout-only drill.

**You already provisioned the lab using a different hostname or zone.** Generate the IAM settings with the original prefix, hostname, and hosted-zone ID to continue managing that workload. Use a new prefix and review the plan when deploying a separate lab. The workflows still accept `LAB_CONFIG_JSON` and `LAB_WRITE_KEY` for existing labs while `AWS_LAB_SETTINGS` is unset.
