# Build a multi-Region storefront on AWS

Northline Supply | Disaster recovery, business continuity, and scalability | About nine minutes

## Introduction

### 0:00-0:28 | Open on the failover

This is Northline Supply, a Black Friday demo store. I’m going to make the primary AWS Region unavailable to shoppers. Watch the address bar as the storefront switches from Virginia to Oregon. Then I’ll place a new order and check what happened to the orders that were already confirmed.

**On screen**

Show the shared HTTPS URL, a Virginia receipt, then the Oregon region label. Cut back to the start of the demo before showing the full sequence.

### 0:28-1:15 | Define the business goal

Imagine this store during a Black Friday sale. One checkout task may go down, a Region may become unreachable, or traffic may climb faster than the service can handle it. Each of those calls for a different response.

A healthy task should take over if one task fails. If Virginia becomes unavailable, Oregon should take shoppers using the same web address. The store also needs to protect inventory and give each customer one confirmed receipt, including when they retry at the worst possible moment.

**On screen**

Open the storefront, add two products to the bag, and point out the serving Region and order ID on the receipt.

<!-- pagebreak -->

## Architecture

### 1:15-2:05 | Follow a shopper’s DNS request

A shopper uses one HTTPS address. Route 53 normally answers with the load balancer in N. Virginia. It checks a separate regional hostname for each storefront. The readiness endpoint asks whether that storefront can still reach its local checkout service.

When Virginia stops passing the check and Oregon is healthy, the DNS answer switches to Oregon. The shopper keeps the same address. A cached DNS answer can delay that switch, so I'll measure it from outside the lab.

**On screen**

Trace the primary and standby DNS arrows. Show the two health checks in Route 53 and the shared hostname. Point out the 30-second record TTL.

### 2:05-2:55 | Follow checkout to the writer

Both Regions already run the storefront and checkout API on ECS with Fargate. Each service can place tasks across two Availability Zones. A public load balancer handles HTTPS. The internal load balancer takes requests from the storefront to the private checkout API.

Both APIs connect privately to the same Aurora Global Database writer address. The browser gives each new order a UUID and keeps it for retries. Checkout reserves stock and writes the receipt in one transaction. Retrying the same UUID returns the original receipt. Aurora replicates from the Virginia writer to the Oregon cluster.

**On screen**

Trace one order from the public ALB through Fargate to the private API, then from the API to the global writer endpoint. Highlight the database replication arrow.

<!-- pagebreak -->

## Deployment

### 2:55-3:43 | Provision the AWS foundation

I provision the lab with Terraform. First I verify the sandbox account, DNS, and the Aurora version in both Regions. Terraform builds two private networks with a peered path for the database clients. It also provisions the load balancers, certificates, Route 53 records, and the Aurora global cluster.

The state lives in a versioned S3 bucket. The database password comes from Secrets Manager for the Terraform invocation and goes into the write-only password setting.

**On screen**

Show the Terraform plan summary, then the two ECS clusters and the Aurora global database. Keep credential values out of frame.

### 3:43-4:35 | Publish one release to both Regions

GitHub Actions builds two Docker images and scans each with Trivy. A high or critical vulnerability with an available fix stops the release. Once both images pass, the workflow uses OpenID Connect to assume a short-lived AWS role. It pushes the scanned images to ECR in both Regions, runs the schema task, then deploys to ECS in Oregon and Virginia.

I start the failover drills after the deployment verifies a test receipt from each regional URL and the shared shop URL.

**On screen**

Open **Validate AWS lab**. Show the **container-scan** job, the Trivy reports, and the container smoke test's UUID replay. After the live deployment, open **Deploy AWS storefront and checkout** and show the OIDC sign-in and three receipt checks. Open the shared shop in Virginia.

<!-- pagebreak -->

## Application failure drills

### 4:35-5:12 | Stop one checkout task

I’ll start with one failed task in Virginia. The internal load balancer still has healthy checkout targets. ECS should start a replacement, while the storefront keeps accepting orders in Virginia.

I’m looking for the new task in ECS and a confirmed order from the same Region. That’s high availability within a Region.

**On screen**

Run **single-task**. Show the stopped task ARN, the replacement task, and a Virginia receipt.

### 5:12-6:15 | Fail the Virginia checkout tier

Now I’ll have the Virginia internal load balancer return a temporary error. The storefront loses its local checkout path, so its Route 53 probe fails. New DNS lookups go to Oregon.

I keep the shared URL on screen and wait for a new receipt in Oregon. During this test, Oregon can still reach the Virginia Aurora writer across the private peering connection. We’ve moved shopper traffic and proved that checkout still works.

**On screen**

Run **regional-checkout**. Show the Virginia readiness failure, the Oregon DNS answer, and the first confirmed Oregon order. Use the full timestamps even if you shorten the waiting footage.

<!-- pagebreak -->

## Database recovery

### 6:15-6:53 | Move the writer while both clusters are healthy

Next I’ll switch the database writer to Oregon while both Aurora clusters are healthy. Aurora synchronizes them before it changes roles. The shop stays in Virginia, and its checkout service reconnects through the same writer address. The drill reads back earlier receipts after the switch.

**On screen**

Run **planned-writer**. Show the Aurora writer change while the shared storefront still reports Virginia. Show the receipt reconciliation.

### 6:53-8:04 | Simulate losing the primary application and database path

For the final drill, I’ll simulate losing Virginia’s storefront and access to its database. Route 53 sends shoppers to Oregon. The catalog can load there while the database writer is recovering.

An observer running in Oregon checks that both Virginia paths have failed and that Oregon is ready to take over. CloudWatch triggers the ARC Region switch plan. The plan promotes the Oregon replica. When checkout reconnects, I’ll submit a new test order, then retry the same order ID and confirm that it returns the same receipt.

Aurora’s replication is asynchronous. I compare the orders the shopper saw confirmed before the fault with the receipts in the recovered database. That tells me what we actually recovered in this drill.

**On screen**

Run **full-region** with the synthetic-data flag enabled. Show the West probe alarm, ARC **PromoteWestWriter**, the Oregon writer, a new Oregon order, and the replay result. Show the fault and recovery times from the artifact.

<!-- pagebreak -->

## Results and close

### 8:04-8:38 | Rehearse the sale traffic

I use Locust to generate a mix of catalog traffic and test orders. I compare CPU in CloudWatch, task counts in ECS, and checkout latency in Locust. If the service added capacity, I show when it happened and compare it with the load I sent.

**On screen**

Show the Locust summary, then cut to the CloudWatch dashboard and ECS service. Use the measured request rate, p95 latency, and task counts from that run.

### 8:38-9:25 | Show the business outcome

My target was two minutes to restore browsing and five minutes to confirm a new order. In the full-region drill, browsing recovered in [browsing time] and checkout confirmed a new order in [checkout time]. After the writer moved, I recovered [count recovered] out of [count acknowledged] acknowledged receipts. I recorded [missing count] missing and [unknown count] still to verify.

This is what I wanted to measure for the business. How long can shoppers wait, and how much order data can we tolerate losing? I’ve linked the Terraform and runbook below so you can repeat the exercise. What recovery targets would you set for your store?

**On screen**

Show `result.json` and `reconciliation.json`. Keep the scenario name on screen. Show the planned return to Virginia and the teardown plan as you close.

**Before recording results**

Replace every bracket with your recorded values. If a target was missed, show the time and the step that delayed recovery. Use the observed order count when discussing data loss.
