# Step 17: Autoscaling and monitoring, built and proven

*Commits: the KEDA, Karpenter, monitoring and alarm code before this page, plus two fixes during the run ("use ECR
PullOnly for the Karpenter node role" and "give Grafana enough memory to start"). Raw outputs are in
`notes/session-cd/`, which is git-ignored.*

## What I was trying to do

After session B the app ran behind an ALB and Argo CD kept it in line with git, but the worker count was fixed and I
couldn't see anything without `kubectl`. This step adds two things and proves both on a real build:

- **Session C, autoscaling**: KEDA scales the worker on the SQS queue depth, and Karpenter adds nodes when the workers
  don't fit and removes them afterwards.
- **Session D, monitoring**: Prometheus and Grafana with a dashboard for the pipeline, and a CloudWatch alarm that emails
  me when a job is dead-lettered.

The runbook I followed is [`docs/runbooks/session-cd.md`](../runbooks/session-cd.md).

## Kubernetes 1.36 this time

Sessions A and B ran on Kubernetes 1.37. Before writing any code I checked each new tool's compatibility table:

| Tool | Pinned | 1.37 | 1.36 |
|---|---|---|---|
| KEDA | 2.21.1 | **not listed** (its table says "v2.21 \| v1.34 - v1.36") | supported |
| Karpenter | 1.15.3 | supported (the 1.37 column says 1.15.x) | supported |
| kube-prometheus-stack | 94.5.0 (operator v0.95.2) | supported (built on client-go v0.37) | supported |

KEDA hasn't been tested on 1.37, so I built this session's cluster on **1.36**. A side effect I liked: Argo CD's docs list
1.33 to 1.36 as tested, so for the first time Argo CD was on a tested version too. The cluster is created fresh each
session, so this isn't a downgrade. The `kubernetes_version` variable still has no default; I pass it every time.

## What I added

| Piece | Where | Notes |
|---|---|---|
| KEDA operator role | `terraform/workloads/keda.tf` | Pod Identity for `keda/keda-operator`, only `sqs:GetQueueAttributes` on the jobs queue |
| ScaledObject + TriggerAuthentication | chart, behind `keda.enabled` | 0 to 10 workers, 5 messages per worker, `identityOwner: keda`; the worker Deployment drops `replicas` when it's on, and the Argo CD Application ignores that field |
| Worker requests | chart values | 500m CPU, 256Mi memory, so the scheduler and Karpenter see demand |
| Karpenter IAM | `terraform/eks/karpenter.tf`, `karpenter-policies/` | node role (with ECR `PullOnly`, like Karpenter's own template) and an `EC2_LINUX` access entry; controller role with five policies converted from Karpenter's CloudFormation template at v1.15.3, minus the interruption-queue policy; Pod Identity for `kube-system/karpenter`; the cluster security group tagged for discovery |
| Subnet tag | `terraform/network` | private subnets carry `karpenter.sh/discovery=vectorpipe` |
| EC2NodeClass + NodePool | `k8s/karpenter/` | AL2023 pinned to `al2023@v20261119`; `m7i-flex.large` and `c7i-flex.large` only, on-demand, `limits.cpu: 8`, consolidate after 1 m, nodes expire after 24 h |
| Monitoring | `k8s/monitoring/` | kube-prometheus-stack values (6 h retention, no volumes, no Alertmanager, nothing exposed) and the Grafana dashboard as a ConfigMap |
| PodMonitors | chart, behind `metrics.enabled` | the worker's metrics port, and the API's `/metrics` |
| KEDA values | `k8s/keda/values.yaml` | Prometheus metrics and a ServiceMonitor on |
| DLQ alarm | `terraform/alerts.tf` | SNS topic with an email subscription, alarm on the DLQ's visible messages |
| Load test | `scripts/load-test.sh` | posts N documents in parallel and counts the 202s |

The vCPU limit comes from the account's quota: 16 on-demand vCPU, of which the two managed nodes use 4. A NodePool limit of
8 leaves room for Karpenter to launch a replacement while it consolidates.

**Why the API is scraped every 30 seconds.** The API's `/metrics` isn't just in-memory counters: every scrape reads document
counts from Postgres and calls SQS `GetQueueAttributes` on both queues. With two API pods that's 2 database reads and 4 SQS
calls per scrape. 30 s keeps that small, and the queue depth is also visible from KEDA's own metric.

## The build

Every plan matched its expected count, with nothing changed or destroyed:

| Layer | Resources | Time |
|---|---|---|
| foundation (permanent) | 3 added: SNS topic, subscription, alarm | |
| network | 19 | 130 s |
| data | 10 | 477 s (in parallel with eks) |
| eks (1.36) | 34: the 15 from before plus 19 for Karpenter | 920 s |
| workloads | 17: the 14 from before plus 3 for KEDA | |

The SNS subscription stayed "pending confirmation" until I clicked the link in AWS's email.

The add-ons went in in this order: External Secrets and the bootstrap manifests, the load balancer controller, Argo CD
(all as in session B), then Karpenter, kube-prometheus-stack, and KEDA last. KEDA has to come after the monitoring stack,
because its values create a ServiceMonitor and that kind only exists once the Prometheus Operator's CRDs are installed.

- **Karpenter**: the EC2NodeClass was Ready on the first apply. It found both private subnets and the cluster security group
  by their tags, resolved the pinned AMI and created its own instance profile. The alias covers the whole AMI family (GPU,
  arm64 and standard variants); Karpenter picks the x86 standard one for these instance types, the same image SSM
  recommends.
- **KEDA through EKS Pod Identity works.** This was the one thing I couldn't confirm beforehand: KEDA's docs describe the
  `aws` provider with IRSA and don't mention Pod Identity. The operator got the Pod Identity credentials injected, the
  ScaledObject was `Ready`, and `keda_scaler_metrics_value` from the SQS scaler read 0 with no errors. No IRSA settings
  were needed.
- **Prometheus** scraped the KEDA operator, both API pods and the worker. KEDA's metric arrived with `namespace="keda"` and
  `exported_namespace="vectorpipe"`, because Prometheus renames a target's own `namespace` label. That's why the dashboard
  filters on `scaledObject="vectorpipe-worker"` and not on the namespace.
- **Argo CD** synced the chart from the temporary `build-temp` branch with KEDA and metrics on: `Synced / Healthy` about 40
  seconds after the apply, with the migration first. The worker sat at 0/0 with an empty queue.

## Grafana was OOMKilled

Grafana went into CrashLoopBackOff while everything else came up. Before changing anything I looked at the pod: the
`grafana` container's last state was **`OOMKilled`, exit code 137**, five restarts, at the **256Mi** memory limit I had set.
Its log showed it registering its built-in APIs on startup, and the readiness probe was refused because it died before
opening port 3000. The two sidecars were fine.

So the limit was my mistake, not a bug in Grafana. I raised it to a 256Mi request and a **512Mi** limit
(the commit "give Grafana enough memory to start"), ran `helm upgrade` with the same pinned chart, and Grafana came up with
0 restarts. Its dashboard sidecar picked up the VectorPipe dashboard straight away.

## Session C: 300 documents

```bash
scripts/load-test.sh http://<alb> 300
```

All 300 were accepted (202) in 26 seconds. A small recorder logged the queue, the workers, Pending pods, NodeClaims and
nodes about every 15 seconds:

| Time | Queue visible / in flight | Workers wanted / ready | Pending | Nodes Ready |
|---|---|---|---|---|
| 17:16:55 | 0 / 0 | 0 | 0 | 2 |
| 17:17:28 | 100 / 0 | 4 / 3 | 1 | 2, first NodeClaim created |
| 17:18:00 | 300 / 0 | 10 / 3 | 7 | 3 of 4 |
| 17:18:31 | 263 / 3 | 10 / 9 | 0 | 5 |
| 17:19:02 | 128 / 10 | 10 / 10 | 0 | 5 |
| 17:20:03 | 0 / 8 | 10 / 10 | 0 | 5 |
| 17:20:34 | 0 / 0 | 10 / 10 | 0 | 5 |
| 17:21:05 | 0 / 0 | 0 | 0 | 5 |
| 17:22:37 | 0 / 0 | 0 | 0 | 4 |
| 17:23:39 | 0 / 0 | 0 | 0 | 2 |

- **Scale out.** Karpenter created its first NodeClaim about 38 s after the load started, and that node was Ready about 36 s
  later. It launched three `c7i-flex.large` nodes, on-demand, on the pinned AMI: 2 to 5 nodes in about 100 s. All 10
  workers were Ready by 17:19.
- **The queue** drained by about 17:20:30, roughly three and a half minutes after the load started.
- **Scale in.** The workers went from 10 to 0 within the 60 s cooldown after the queue emptied. Karpenter then removed the
  empty nodes, back to 2 by 17:23:39, about two and a half minutes after the workers were gone.

From the Grafana dashboard during the run: queue 300 to 0 by about 17:20, workers 0 to 10 to 0, nodes 2 to 5 to 2 (back by
about 17:24), **0 failed attempts**, and a job duration **p95 of about 4.8 s**.

**Requests versus usage.** Each worker used about **0.02 cores** against its **500m** request. Karpenter scales on requests,
not on usage, so the three extra nodes were bought for CPU nobody used: the simulated job mostly sleeps. With requests near
real usage, all ten workers would have fit on the two managed nodes and Karpenter wouldn't have launched anything. Right-
sizing the requests from measured usage is future work.

## Session D: the alarm

I put one message on the jobs queue that the worker can't process:

```bash
aws sqs send-message --queue-url <jobs queue> --message-body '{"poison": true}'
```

| Time | What happened |
|---|---|
| 17:47:14 | sent; KEDA started one worker for it |
| about 17:48:45 | in the dead-letter queue, about 90 s later |
| 17:49:29 | the worker scaled back to 0 |
| 17:51:56 | alarm **OK to ALARM**, about 3 minutes after the message landed; SNS action executed, email sent |
| 17:52:58 | I checked the dead-letter queue held only that message (by its ID), then purged it |
| 17:55:56 | alarm **ALARM to OK**, about 3 minutes after the purge; second email sent |

The message reached the dead-letter queue faster than three visibility timeouts would suggest: the worker rejects an
invalid message straight away instead of waiting, so the three receives came quickly. The alarm delay is CloudWatch's: SQS
metrics arrive a few minutes late.

My first attempt at the purge refused to run, which was the check working as intended but too strictly: receiving with a
visibility timeout of 0 returned the one message three times in a single call. I changed the check to compare unique
message IDs, and it then purged.

**Lost logs.** I wanted the worker's own "rejected" log lines as evidence, but KEDA had already scaled the worker to zero and
its logs went with the pod. The dead-letter queue's contents and the alarm history are the evidence instead. Central logging
(Loki or CloudWatch Logs) is future work, so that a pod's logs outlive the pod.

The alarm also sent one OK email right after the foundation apply, when it first moved from "insufficient data" to OK.

## Tearing it down

The controllers create AWS resources that Terraform doesn't know about, so they go first, while the controllers still run:

1. **The Argo CD Application.** Its finalizer removed the Ingress, the ScaledObject and the workloads; the ALB, its target
   groups and its security groups were gone about 20 seconds later.
2. **Karpenter's nodes.** The extra nodes had already been consolidated away, so `kubectl delete nodepool --all` had no
   NodeClaims to remove. I then deleted the EC2NodeClass, which let Karpenter delete the instance profile it had created,
   and checked that no instance tagged `karpenter.sh/nodepool` was left.
3. **The namespace and the six charts**: kube-prometheus-stack, KEDA, Karpenter, Argo CD, the load balancer controller,
   External Secrets.
4. **The layers in reverse**, each from a saved destroy plan whose count I checked first:

| Layer | Destroyed | Time |
|---|---|---|
| workloads | 17 | |
| eks | 34 | 343 s |
| data | 10 | 188 s |
| network | 19 | 68 s |

5. **The temporary branch.** `git push origin --delete build-temp`.

The leak check came back empty for EKS clusters, RDS instances and instance snapshots, NAT gateways, EC2 instances, Elastic
IPs, EBS volumes, load balancers, target groups, non-default VPCs, network interfaces, non-default security groups, Secrets
Manager, launch templates and Karpenter's instance profiles. The state files show 0 resources for network, data, eks and
workloads, and 19 for the foundation, which now includes the SNS topic and the alarm (back in OK). The only thing outside
this project is still the old Aurora cluster snapshot.


## Honest limits

- Placeholder embeddings: 16 dimensions from a deterministic fake.
- The app still connects as the RDS master user.
- HTTP only, restricted to one IP; no certificate or domain.
- The image tag is passed through the generated Argo CD Application, not committed. The image deployed was the newest from
  `main`, because CI doesn't build the temporary branch.
- One NAT gateway for both AZs.
- No Karpenter interruption handling: no interruption queue, because the nodes are on-demand only.
- Prometheus keeps 6 hours in an emptyDir.
- Worker requests are about 25 times real CPU usage.
- No central logging.
- Each demo ran once.
