# Interview notes

One entry per tool. Each says what it does, why it is in this project, what breaks without it, and what I would change
for production. Everything here is something I actually built and ran in this repo.

## Terraform layers

**What it does.** Terraform describes AWS resources as code and makes the real account match it. I split it into layers
(`foundation`, `network`, `data`, `eks`, `workloads`), each with its own state file in S3, and the upper layers read the
lower ones through `terraform_remote_state`.

**Why it's here.** The cheap, permanent things (S3, SQS, ECR, IAM) must survive, and the expensive hourly things (NAT, RDS,
EKS) must be destroyed after every session. Separate states let me destroy one layer without touching another.

**What breaks without it.** I'd be clicking through the console, nothing would be repeatable, and I'd forget something that
bills by the hour. The ordering rules (build network, data, eks, workloads; destroy in reverse) are encoded in how the layers
depend on each other.

**In production.** Run `plan` and `apply` from CI with review instead of from a laptop, add a state-locking and drift
alarm, split environments into separate accounts, and use modules for the repeated parts.

## EKS

**What it does.** A managed Kubernetes control plane. AWS runs the API server and etcd; I run the nodes (a managed node
group) and what's on them.

**Why it's here.** It's what the Helm chart, Argo CD and Pod Identity all assume. It also lets me practise the real
operational story: access entries, a restricted public endpoint, and node groups.

**What breaks without it.** Nothing else on the cluster side exists. I'd have to run the containers on something simpler
(ECS or a VM) and lose GitOps and per-pod IAM roles.

**In production.** Private API endpoint behind a VPN or bastion instead of a public one limited to my IP, a NAT gateway per AZ,
more than two nodes with autoscaling, and a tested upgrade process. Sessions A and B ran on 1.37; for C and D I chose 1.36, because KEDA 2.21 isn't tested on 1.37
(and 1.36 is also inside Argo CD's tested range). Checking every add-on's compatibility table before choosing a version is
the real lesson.

## Pod Identity

**What it does.** Gives each Kubernetes service account its own IAM role. The node's agent hands the pod short-lived
credentials, and boto3 picks them up with no configuration.

**Why it's here.** The API, the worker, External Secrets and the load balancer controller each need different AWS permissions,
and I didn't want AWS keys in any pod. I proved it by asking each pod who AWS thinks it is.

**What breaks without it.** I'd need long-lived keys in Secrets, or I'd give every pod the node's broad role. Also: credentials
are injected when a pod starts, so an association created after the pod needs a restart.

**In production.** Same mechanism, with the roles scoped even tighter and a policy review whenever the app's AWS calls change.

## External Secrets Operator

**What it does.** Copies a secret from AWS Secrets Manager into an ordinary Kubernetes Secret and keeps it in sync.

**Why it's here.** RDS generates and manages the database password, so I never see it. Only the operator's role can read that
secret; the app pods get a copy as a Kubernetes Secret and never get Secrets Manager access themselves.

**What breaks without it.** I'd have to read the password and put it in the cluster by hand, which means I'd handle it and
it would go stale when RDS rotates it. Order also matters: the migration needs the secret, so it must sync before the app
installs, and the namespace should be deleted before the operator is uninstalled or it can get stuck.

**In production.** Enable rotation and a short refresh interval, give the app its own database user instead of the master one,
and alert when a sync fails.

## Helm chart

**What it does.** Templates the Kubernetes objects (ConfigMap, API and worker Deployments, Service, migration Job, optional
Ingress) from a values file.

**Why it's here.** The same chart installs by hand with `helm install` or through Argo CD, and the AWS-specific values (bucket,
queue URLs, database host) are generated from Terraform outputs instead of being typed.

**What breaks without it.** I'd keep several near-identical YAML files in sync by hand and would likely drift between
environments. The `required` checks in the chart fail loudly when a value is missing instead of deploying something half-configured.

**In production.** Version and publish the chart, add readiness probes that really check the database and queue, resource
requests and limits, a PodDisruptionBudget, and a NetworkPolicy.

## AWS Load Balancer Controller

**What it does.** Watches for Ingress objects and creates the ALB, its target groups and its security groups in AWS. With
`target-type: ip` the ALB sends traffic directly to pod IPs.

**Why it's here.** It's how the API gets a real address instead of `kubectl port-forward`. The `inbound-cidrs` annotation is the
only thing protecting the public ALB, so I checked the resulting security group rule directly.

**What breaks without it.** An Ingress would just sit there with no address. Teardown has a trap too: the controller creates
the ALB, not Terraform, so destroying the cluster first would orphan the ALB, keep it billing and block deleting the VPC.

**In production.** HTTPS with an ACM certificate and a domain, WAF in front, access logs, and the allowed CIDR replaced by a real
auth layer.

## Argo CD

**What it does.** Watches a git repo and keeps the cluster matching it. With automated sync, prune and self-heal, a manual change
to the cluster is reverted and a push to git is rolled out.

**Why it's here.** It replaces my hand-run `helm install`. I saw both behaviours: a manual scale to 5 was reverted in about two
seconds, and a replicas change pushed to git synced in under three minutes with no `helm` command.

**What breaks without it.** Nothing keeps the cluster equal to git, so a manual change would stay there silently. Note it only
polls every three minutes by default (no webhook here), and the image tag lives in the generated Application, not in git.

**In production.** A webhook for instant sync, the image tag committed in git (for example by CI updating a values file), the
UI behind SSO and never exposed, and a separate Argo CD per environment or project-level RBAC.

## SQS and the dead-letter queue

**What it does.** SQS is the queue between the API and the worker. A message that is received but not deleted comes back after
the visibility timeout, and after three receives SQS itself moves it to the DLQ.

**Why it's here.** It decouples the fast API from the slow work and gives at-least-once delivery. The worker deletes a message only
after the work is done, so a crashed worker's job is redelivered; I've shown that on real AWS with two workers.

**What breaks without it.** The API would have to do the work itself, or I'd build my own queue and retry logic. And delivery is
at-least-once, so the same job can run twice; the atomic conditional update that claims a job is what keeps that correct.

**In production.** Alarms on the DLQ depth and the age of the oldest message, a redrive process for parked messages, KMS
encryption. Scaling workers on queue depth is now done with KEDA (below), and the DLQ alarm exists.

## GitHub OIDC for CI

**What it does.** The CI job proves who it is to AWS with a short-lived token from GitHub, and AWS lets it assume the
`vectorpipe-ci` role. No AWS keys are stored in GitHub.

**Why it's here.** CI needs to push images to ECR. The role's trust policy only accepts pushes to `main` of this exact repo, and I
used GitHub's immutable subject (with owner and repo ids) after the plain name-based subject didn't match.

**What breaks without it.** I'd store access keys as GitHub secrets, which leak and don't expire. And if the trust condition is too
loose, any workflow in any branch could push images.

**In production.** Separate roles for build and deploy, image signing and scanning gates before a tag can be deployed, and the
deploy step driven by a git commit rather than a tag passed by hand.

## KEDA

**What it does.** KEDA scales a Deployment on an external signal. Here a ScaledObject watches the SQS jobs queue and runs
one worker per 5 messages (visible plus in flight), from 0 up to 10, by managing an HPA for the worker.

**Why it's here.** The worker's real load is the queue, not its CPU, so a CPU-based HPA would scale on the wrong thing. With
an empty queue the worker runs zero pods. Under a 300-document load it went 0 to 10 and back to 0 within a minute of the
queue emptying.

**What breaks without it.** The worker count is fixed: too few and the queue backs up, too many and they idle. KEDA also
needs `replicas` left out of the Deployment, and Argo CD told to ignore it, or the two fight over the number.

**In production.** Tune `queueLength` from measured job time, keep a minimum of 1 if cold starts matter, and alert when KEDA
can't read its scaler. KEDA's docs describe the `aws` provider with IRSA; I proved it also works with EKS Pod Identity
(the ScaledObject was Ready and the scaler read the queue with no IRSA settings).

## Karpenter

**What it does.** Karpenter watches for pods that can't be scheduled and launches EC2 instances that fit them, then removes
nodes that are empty or underused. A NodePool says what it may launch; an EC2NodeClass says how (AMI, role, subnets,
security groups, found by tag).

**Why it's here.** KEDA can ask for 10 workers, but two nodes can't hold them. Karpenter created its first node 38 s after the
load started, it was Ready 36 s later, and the extra nodes were gone about 2.5 minutes after the workers scaled to zero.

**What breaks without it.** Pods stay Pending, or I size the node group for the peak and pay for it all day. Teardown matters
too: Karpenter's instances aren't in Terraform, so the NodePool must be deleted (and the nodes gone) before the cluster.

**In production.** An interruption queue for spot and rebalance events (I have none, because I'm on-demand only), right-sized
requests (Karpenter scales on requests, and my workers requested 25 times the CPU they used), and a pinned AMI that is
bumped on purpose.

## Prometheus and Grafana

**What it does.** kube-prometheus-stack installs the Prometheus Operator, Prometheus, Grafana, kube-state-metrics and the node
exporter. PodMonitors and ServiceMonitors tell Prometheus what to scrape; Grafana loads dashboards from labelled ConfigMaps.

**Why it's here.** To see the system move: queue depth, worker replicas, jobs per second, failures, job duration, pod CPU and
memory, node count. The API's `/metrics` queries Postgres and SQS on every scrape, so it's scraped every 30 s and not faster.

**What breaks without it.** I'd be guessing from `kubectl get` and logs. Two things bit me: KEDA's metric arrives with its
`namespace` label renamed to `exported_namespace` (it's scraped from the `keda` namespace), so the dashboard filters on the
ScaledObject name; and Grafana 13 was OOMKilled at a 256Mi limit, which I found from the pod's last state (exit 137,
`OOMKilled`) before changing anything, and fixed with a 512Mi limit.

**In production.** Persistent storage and longer retention (I keep 6 h in an emptyDir), Alertmanager routing, Grafana behind
SSO, and central logs (Loki or CloudWatch Logs) next to the metrics.

## CloudWatch alarm and SNS

**What it does.** A CloudWatch alarm watches the dead-letter queue's `ApproximateNumberOfMessagesVisible`; at more than 0 for
one minute it goes to ALARM and publishes to an SNS topic that emails me, and it emails again when it returns to OK.

**Why it's here.** A message in the DLQ means a job failed every attempt, and nobody looks at a queue unprompted. It lives in
the foundation layer, so it keeps watching between sessions for cents a month.

**What breaks without it.** Failed jobs pile up silently for 14 days and then expire. In the demo a poison message was
dead-lettered about 90 s after it was sent, and the alarm fired about 3 minutes later; SQS metrics arrive with a delay, so
this is minutes, not seconds.

**In production.** A runbook link in the alarm, a redrive procedure for parked messages, an alarm on the age of the oldest
message in the main queue, and delivery to a pager or chat instead of one mailbox.

## Two fixes I'd make next

**A preStop drain hook on the worker.** When KEDA scales in or Karpenter drains a node, the worker gets SIGTERM, finishes the
job in hand and exits, within a 120 s grace period. If a job outlived that, its message would come back after the visibility
timeout and run again, which is safe (processing is idempotent) but wasteful. A preStop hook that tells the worker to stop
receiving first, and waits for the current job, makes scale-in clean by design instead of by timing.

**An Argo CD webhook.** Argo CD polls git every 3 minutes, so in session B a push took just under 3 minutes to sync. A GitHub
webhook to Argo CD makes it immediate. I didn't add one because the Argo CD server is never exposed (port-forward only), and a
webhook needs an endpoint GitHub can reach.
