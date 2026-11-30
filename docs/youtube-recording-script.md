# Can checkout survive an AWS Region failure?

Northline Supply | AWS disaster recovery tutorial | About 13 minutes

## The order in flight

### 0:00-0:35 | Open on the retry

A shopper clicks **Place order**. The request reaches Virginia, but the connection drops before the receipt comes back. By the time the shopper hits Retry, the store is answering from Oregon. How does Oregon know whether Virginia already accepted their order?

I built Northline Supply, a Black Friday storefront on AWS, to test that question. I’ll take Virginia out of the shopping path, watch for the first order Oregon can confirm, and look up the receipts the store issued before the switch.

**On screen**

Open on the checkout button. Cut to two clips from the drill with the same shop URL visible and the serving Region changing from Virginia to Oregon. End the opening on a receipt UUID. Use the dropped connection as the setup for the question.

### 0:35-1:20 | Establish the healthy baseline

Here’s the store before we introduce a fault. The shared address is serving from N. Virginia, and I can place a test order. Oregon is already running both application services. I can send a test order through its regional address, too.

During the drill, I’ll time how long it takes to browse the catalog from Oregon and how long it takes to confirm a new order there. The recovery time objective, or RTO, is the downtime the business can tolerate. I’m setting two minutes for browsing and five for checkout. An external test client will also log the IDs of the orders it sees confirmed.

**On screen**

Place one order through the shared URL. Show the Virginia Region badge and receipt. Then show both direct regional URLs healthy and put the two recovery targets on screen.

<!-- pagebreak -->

## How requests and orders travel

### 1:20-2:35 | From the browser to the checkout service

Shoppers use one HTTPS address. Its Route 53 failover records point to Virginia as primary and Oregon as secondary. Route 53 probes each regional hostname directly. The probe hits `/traffic-ready`, which checks whether the storefront can reach its local checkout service. The database has a separate readiness signal.

Once the browser has an address, it connects to that Region’s public Application Load Balancer. The load balancer presents a certificate from AWS Certificate Manager and forwards the request to a storefront task. For checkout, that task calls an internal load balancer in the same Region, which forwards to the private checkout API.

Both services run on Amazon ECS with Fargate. Each can place tasks across two Availability Zones and scale independently. That gives us somewhere to send a request when a single task goes away, before we ever need the second Region.

**On screen**

Open the architecture diagram and trace the path from Route 53 to the public load balancer, storefront, internal load balancer, and checkout API. Highlight the two regional `/traffic-ready` probes.

### 2:35-3:55 | What happens when the customer retries

Virginia starts as the writer in Aurora Global Database. Oregon has a secondary cluster. Both checkout APIs connect over TLS to Aurora’s global writer endpoint. VPC peering gives an API a private route when it’s in a different Region from the writer. Aurora updates that endpoint when the writer moves.

When the shopper hits Retry, the browser sends the same order UUID and cart it saved on the first attempt. The shared hostname keeps that browser storage available after the Region changes. PostgreSQL uses the UUID as the order’s primary key. It handles concurrent attempts for that ID one at a time. The first successful attempt reserves stock and records the receipt in one transaction. A matching retry returns the saved receipt before touching inventory. After a failover, that receipt is available if the order replicated to Oregon.

**On screen**

Trace the API’s connection to the global writer endpoint. Show a test checkout returning HTTP 201, then resend the same order and show the HTTP 200 response and matching receipt UUID. Keep the checkout code out of frame.

<!-- pagebreak -->

## From source code to two running Regions

### 3:55-4:45 | Build the foundation with Terraform

I delegate shop.akuphecloud.com to Route 53 and set up GitHub’s OIDC trust in IAM. Then I open **Provision AWS lab** in GitHub Actions. The workflow signs in with a temporary AWS role, verifies public DNS and Aurora availability, and generates a Terraform plan. I review it and run the workflow again to apply it.

Terraform stores its state in a versioned S3 bucket. The checkout tasks get the database credential from Secrets Manager when they start. The ECS services start empty so the infrastructure can be provisioned before the first application image is published.

**On screen**

Show the IAM provisioning role and the delegated public zone, then the OIDC sign-in and Terraform plan in **Provision AWS lab**. Cut to the two ECS clusters and to Aurora with Virginia marked as writer.

### 4:45-6:15 | Show what can stop a release

Trivy blocked both original Docker images. The release policy stops any image with a high or critical vulnerability that has a published fix. I patched the Debian packages and moved npm to the build stage. Both rebuilt images passed. Then GitHub Actions started them with read-only filesystems, placed a test order, and replayed its UUID to verify the receipt.

The release workflow builds and scans its own images. After both pass, GitHub Actions uses OpenID Connect to get temporary AWS credentials. The IAM trust policy ties that role to this repository and its deployment environment. The workflow pushes the scanned images to Amazon ECR in both Regions and tells ECS exactly which image digest to run. It rolls out Oregon first, then Virginia. Before game day, I check for a receipt from each regional URL and from the shared shop address.

**On screen**

Show the blocked Trivy run, then the passing **Validate AWS lab** run with the `container-scans-1` artifact and UUID replay. Use the live **Deploy AWS storefront and checkout** run to show the scan, OIDC sign-in, and three receipt checks in that order.

<!-- pagebreak -->

## Game day begins in Virginia

### 6:15-6:55 | Stop one checkout task

I’ll start by stopping one checkout task in Virginia. There’s another healthy target in that Region, so the internal load balancer still has somewhere to send orders. ECS starts a replacement to bring the service back to its desired count.

I’m looking for two pieces of evidence. The service needs a new task, and the shop needs to confirm an order while it’s still serving from Virginia. This drill tests recovery inside one Region.

**On screen**

In GitHub Actions, open **AWS failover game day** and run **single-task**. Show the stopped task and its replacement in ECS, then the receipt from the shared URL with Virginia still serving it.

### 6:55-8:00 | Make the regional checkout path fail

Now I change Virginia’s internal load balancer to return HTTP 503. The storefront is still up, but it can’t reach its local checkout API, so the regional health check fails. Once Route 53 sees Virginia as unhealthy and Oregon as healthy, fresh lookups for shop.akuphecloud.com can return IP addresses from Oregon’s load balancer. Existing connections and cached answers affect when an individual shopper switches.

The shopper’s next order reaches the checkout service in Oregon. That service sends the write to Virginia through the peered network. On this screen, Oregon appears on the receipt and Virginia appears next to the database writer. The store can keep taking orders with those two roles in different Regions.

**On screen**

Run **regional-checkout**. Put Virginia’s failing `/traffic-ready`, the Oregon DNS answer for the shared hostname, and the first confirmed Oregon receipt in sequence. Keep the Aurora console visible long enough to show Virginia is still the writer.

<!-- pagebreak -->

## Move the database writer

### 8:00-8:50 | Rehearse a planned switchover

With both Aurora clusters healthy, I can move the writer on purpose. Aurora first synchronizes Oregon with Virginia, then changes which cluster accepts writes. The public store stays in Virginia. Its checkout API reconnects through the same global writer endpoint, and the next order commits in Oregon.

This tests what happens to the app’s database connections when the writer changes. The checkout API drops failed connections and opens new ones using the same hostname. I’ll verify a new order, look up an earlier receipt, then return the writer to Virginia for the next drill.

**On screen**

Run **planned-writer**. Show the Aurora writer badge move to Oregon while the storefront continues to report Virginia. Read back a saved receipt before showing the return to the baseline.

### 8:50-9:50 | Simulate losing the primary paths

The final drill takes away two things at once. I configure Virginia’s public load balancer to return 503, and I block client connections to PostgreSQL on port 5432 in the Virginia database subnets. This is a sandbox with synthetic orders. The fault cuts access to the application and database from the client side. Aurora’s underlying replication can still be running during the simulation.

Keep watching the same shop address. Oregon can serve the catalog from its storefront container while the writer is recovering. The next milestone is a confirmed order. For that, Oregon needs a writable database it can reach.

**On screen**

Run **full-region** with **Allow the full-region drill to force-promote the synthetic database** selected. Show the fault timestamp, the same URL serving the catalog from Oregon, and checkout’s writer-readiness indicator.

<!-- pagebreak -->

## Recover in Oregon and account for the orders

### 9:50-10:50 | Watch automatic promotion

A Lambda function in Oregon checks both sides. It sees that Virginia’s shop and PostgreSQL connection fail, verifies that Oregon’s application and database are reachable, and checks that Oregon’s replica is eligible for promotion. It also verifies that Virginia is still the designated writer.

CloudWatch needs two qualifying one-minute periods before the alarm triggers the Region switch plan in Amazon Application Recovery Controller, or ARC. ARC runs its Aurora failover step to promote Oregon. Once the checkout API reconnects, the test client submits a new order in Oregon and replays the same UUID.

**On screen**

Show the CloudWatch alarm and the ARC step **PromoteWestWriter**. Confirm the writer in Aurora, then show the fresh Oregon receipt and the replay result in `receipt-after.json`.

### 10:50-12:05 | Read the recovery times and the ledger

I started both clocks at fault injection. The test client got its first successful Oregon catalog response in [browsing time]. After the game-day workflow saw Oregon become the writer, the test client confirmed a new Oregon order. That was [checkout time] after fault injection. Here’s how those times compare with the two-minute browsing and five-minute checkout targets.

Aurora replicates across Regions asynchronously, so a forced promotion can leave recent writes behind. The recovered store found [recovered count] of the [acknowledged count] orders in the test ledger. [Missing count] were reported missing, and [unknown count] still need verification. The recovery point objective, or RPO, is how much recent data the business can afford to lose, measured in time. I use the receipt timestamps and Aurora’s replication lag around the fault to put those counts in context.

**On screen**

Show `result.json` beside `reconciliation.json`. Highlight the two elapsed times, the number of confirmed receipts found, and any missing or unverified IDs. Show the Aurora replication-lag chart around the fault.

**Before recording results**

Replace each bracketed field with the measured value. If checkout misses its target, identify the step that took the time. If every acknowledged receipt was found, say that all of them were found in this run. Keep failed lookups visible as unverified until they’re resolved.

<!-- pagebreak -->

## Return to Virginia and close

### 12:05-12:50 | Restore the baseline and check capacity

To return to Virginia, I reopen the database path and wait for both clusters to be healthy. Then I use a planned switchover to move the writer back and restore Virginia’s public listener. Once the primary health check passes, Route 53 can return Virginia for new DNS queries again.

With the baseline restored, I use Locust to send a burst of browsing and checkout traffic. Each ECS service can scale from two tasks to six based on average CPU. I compare the observed task counts with the request rate, checkout success, and latency.

**On screen**

Show the writer and shared storefront back in Virginia. Run **load-test** in **AWS failover game day**, then use the Locust report and ECS task-count chart for the observed scaling activity and 95th-percentile latency.

### 12:50-13:25 | Give the business its answer

For the shopper who hit Retry, I can check that UUID in Oregon. If the receipt is there, I can give it to the customer. If it’s missing, the team has the order ID it needs to investigate. The store owner also knows how long checkout took to recover.

The source and runbook are linked below. If your primary Region failed during your biggest sale, how long could you wait for the next confirmed order?

**On screen**

End on the shared URL and the recorded browse, checkout, and receipt results. Put the repository on screen as the narration closes.

<!-- pagebreak -->

## Recording references

Use the real validation footage for the build and scan segment. The live AWS workflow supplies the promotion, failback, and recovery footage. Use the game-day run for the figures on screen, including any failed checks.

- **Project files and procedures.** Use the architecture image from the repository and follow the runbook for deployment and each drill. [Architecture](https://github.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/blob/main/docs/northline-aws-architecture.png) · [Runbook](https://github.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/blob/main/docs/aws-runbook.md)
- **Container security footage.** The first run below shows the release policy catch fixable findings. The second shows both rebuilt images passing and the two running containers confirming a UUID replay. [Blocked scan](https://github.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/actions/runs/46217242878) · [Passing validation](https://github.com/akupheaws/Multi-Region-Disaster-Recovery-on-AWS/actions/runs/46217397464)
- **Traffic and AWS identity.** [Route 53 active-passive failover](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover-types.html) · [GitHub OIDC for AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)
- **Writer recovery.** [Aurora global writer endpoint](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-connecting.html) · [Aurora switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html) · [ARC alarm triggers](https://docs.aws.amazon.com/r53recovery/latest/dg/working-with-rs-triggers.html) · [ARC’s Aurora execution step](https://docs.aws.amazon.com/r53recovery/latest/dg/aurora-global-database-block.html)
