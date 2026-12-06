# Step 16: Running the ALB and Argo CD for real

*No code changes in this step except two demo commits (a replicas bump and its revert). This page is the
record. Raw outputs are in `notes/session-b/`, which is git-ignored.*

## What I was trying to do

Step 15 prepared an ALB Ingress and an Argo CD Application but ran nothing. This step builds the whole
environment, installs the AWS Load Balancer Controller and Argo CD, has Argo CD deploy the chart from git, proves
the app works through the ALB, and then breaks things on purpose to see what the cluster does about it.

## Where I started

| Check | Result |
|---|---|
| Foundation `terraform plan` | no changes (16 resources) |
| Test suite, with the pending dashboard change | 175 passed |
| Leak check (EKS, RDS, NAT, EC2, Elastic IPs, load balancers) | all empty |
| Image tag | newest in ECR was the tip of `main` (a commit made after the one I expected); I checked that nothing under `app/`, the Dockerfile or `requirements.txt` changed in between, so the app code is identical |
| My IP | `ifconfig.me` returned an IPv6 address; I used the IPv4 one from `checkip.amazonaws.com`, because the `/32` the script and EKS need is IPv4 |

## Part 1: Building the layers

Each layer was planned first, the counts compared with what I expected, and only then applied from the saved plan.

| Layer | Plan | Time |
|---|---|---|
| network | 19 to add | 149 s |
| data | 10 to add | 478 s (in parallel with eks) |
| eks (Kubernetes 1.37) | 15 to add | 680 s |
| workloads | 14 to add (10 + 4 for the controller) | 15 s |

Nothing was changed or destroyed in any plan. Two nodes were `Ready` on v1.37.1 about a minute and a half after the
eks apply finished, and the system pods (`aws-node`, `coredns`, `kube-proxy`, `eks-pod-identity-agent`) were all
`Running`.

One hiccup, mine and not the infrastructure's: I ran `terraform init` for the eks layer with its output silenced, it
didn't finish, and the following `plan` stopped with "Required plugins are not installed". Running `init` again with
the output visible fixed it, and the plan then matched. The silenced init is what hid the real problem.

## Part 2: Cluster add-ons

**External Secrets** (chart 2.12.0) went in first. All three deployments rolled out, the CRDs serve `v1`, the
`ClusterSecretStore` was `Valid`, and `db-credentials` showed `SecretSynced` with exactly the keys `DB_USER` and
`DB_PASSWORD_ENCODED` (names only; I never looked at the values).

**AWS Load Balancer Controller** (chart 3.6.0) was installed with the cluster name, region and VPC ID set explicitly
and the service account named `aws-load-balancer-controller`. The Pod Identity association for it already existed
from the workloads layer, so it started with credentials. Both replicas became ready and the log had no
`AccessDenied`, no unauthorized and no VPC errors.

**Argo CD** (chart 10.10.2, Dex and notifications off, the ApplicationSet controller scaled to zero) rolled out
cleanly: server, repo-server, Redis and the application controller were all `Running`, and every Service is a
`ClusterIP`, so nothing is exposed. This was the part I was least sure about, because Argo CD's docs only list
Kubernetes 1.33 to 1.36 as tested and the cluster is 1.37. I searched every Argo CD pod's log for errors, fatals and
"unsupported" or "incompatible" and found nothing.

## Part 3: Deploying through Argo CD

```bash
scripts/gen-argocd-app.sh <image tag> <my ip>/32
kubectl apply -f k8s/argocd/application.yaml
```

| Step | What I saw |
|---|---|
| Application applied | `OutOfSync / Missing` for a few seconds, then `Synced / Healthy` about 40 seconds after I applied it |
| Migration | the Job ran as a **PreSync** hook (`hookPhase: Succeeded`) before anything else |
| Pods | API x2 and the worker `Running` |
| Ingress | got an ALB address 37 seconds after the sync |
| `curl http://<ALB>/health` | `200`, `{"status":"ok"}`, about a minute after the ALB was created (until then the DNS name wasn't answering) |
| Targets | both pod IPs `healthy` |

Applying the file printed a warning that Argo CD's finalizer name isn't domain-qualified. It's cosmetic and the finalizer
works; I left it alone.

**The pipeline through the ALB.** I uploaded a small text file to `POST /documents`: `202`, then `PENDING`,
`PROCESSING`, `COMPLETED` with 1 attempt. The result has 1 chunk of 16 dimensions. S3 had `raw/<id>` (37 bytes) and
`processed/<id>.json` (490 bytes), and both the jobs queue and the dead-letter queue were at 0.

## Part 4: Is the ALB really locked to my IP?

I did **not** test this from outside. I meant to try the URL from my phone on mobile data and expect a timeout, but I
skipped that test, so the restriction was verified by **inspecting the security groups**, not by an external network
test. What I found:

- The ALB has two security groups. One has a single inbound rule: TCP 80 from my `/32`. The other has no inbound rules.
- No rule anywhere allows `0.0.0.0/0` or `::/0`. I counted them: zero in both.
- The Ingress annotation `alb.ingress.kubernetes.io/inbound-cidrs` carries the same `/32`.

That shows the configuration is right. It is not the same as seeing a request from another network get dropped.

## Part 5: Breaking it on purpose

**a. Self-heal.** I scaled the API to 5 with `kubectl scale`. Argo CD put it back to 2 within about two seconds, and
the three extra pods were terminated. That is `selfHeal` doing what it says.

**b. Drift through git.** I raised `api.replicas` from 2 to 3 in `values.yaml`, committed and pushed. Argo CD noticed on
its own and synced the Deployment to 3/3 without any `helm` command. It took **just under 3 minutes**, which is Argo
CD's default polling interval: I have no webhook, so it only sees a push on its next refresh. I then reverted the commit
with `git revert` (no history rewriting) and pushed; it went back to 2/2 about 3 minutes 40 seconds later.

**c. Killing an API pod.** I polled `/health` every half second (120 requests) while deleting one API pod. **119 returned
200 and one failed** (a timeout, about two seconds after the delete). The ALB took a moment to stop sending to the pod
that was going away. So a pod deletion is not completely invisible, and I now know the number.

**d. Killing the worker mid-job: not demonstrated.** I tried twice. The simulated job takes about 3 seconds, and
`kubectl delete` itself takes nearly that long to be issued, so both times the job had already finished and the message
was gone before the pod died; both documents ended `COMPLETED` on attempt 1 and nothing was reclaimed. I didn't keep
tuning the timing to get a lucky hit. The redelivery path has been shown before, against real AWS with two workers
([step 7](07-live-verification.md)); what I haven't shown is that case on this cluster. The queue and the dead-letter
queue were both at 0 afterwards.

## Things that differed from what I expected

- **The row says `COMPLETED`, not `done`.** That is the app's real status name.
- **The ALB took about a minute after it was created before it answered.** The Ingress address appears first.
- **Argo CD's reaction to git is slow by default**, about three minutes, which matters if you expect a push to deploy
  immediately.

## Honest limits

- HTTP only on port 80. There is no certificate and no domain.
- The ALB is restricted to one IP, and I verified that by reading the security groups, not by an outside test.
- The image tag is passed through the generated Application (git-ignored), not committed, so git alone doesn't say which
  image is running.
- Argo CD 3.5 ran on Kubernetes 1.37 without errors in this short session, but that is one session, not a support
  statement.
- The embeddings are placeholders (16 dimensions), not a real model.
- The worker is still a single replica, the app still connects as the master database user, and `/health` still doesn't
  check the database or queue.
- I did not demonstrate the worker-crash reclaim on this cluster (see 5d).

## Tearing it down

I said the word and it came down in the order the runbook insists on.

1. **The Application first.** `kubectl delete application vectorpipe` removed the Ingress through its finalizer, and the
   controller then deleted the ALB. The load balancer list was empty about 20 seconds after the delete. Before going on
   I checked that no load balancer, no target group and no security group tagged `elbv2.k8s.aws/cluster` was left.
2. **Namespace, then the Helm releases.** I deleted the `vectorpipe` namespace before uninstalling anything, then
   uninstalled Argo CD, the load balancer controller and External Secrets. Helm kept the three Argo CD CRDs by their
   resource policy, which doesn't matter because the cluster is destroyed next.
3. **The layers in reverse, each from a saved destroy plan whose count I checked first.**

| Layer | Destroyed | Time |
|---|---|---|
| workloads | 14 | 13 s |
| eks | 15 | 372 s |
| data | 10 | 129 s |
| network | 19 | 89 s |

The leak checks all came back empty: EKS clusters, RDS instances and clusters, NAT gateways, EC2 instances, Elastic IPs,
EBS volumes, load balancers, target groups, non-default VPCs, network interfaces, non-default security groups, tagged
security groups and Secrets Manager. The state files in S3 show 0 resources for network, data, eks and workloads and 16
for the foundation, and the only project roles left are `vectorpipe-ci` and `vectorpipe-dev`. I read the counts straight
from the state files, because earlier in the project `terraform state list` printed 0 when it had actually failed
to run.

One thing outside this project is still there: the old Aurora cluster snapshot `database-1-final-snapshot`.

I also deleted the generated `application.yaml` and `values-aws.yaml`, which held the old endpoints.

## Still open

- The worker-crash demo (5d) still hasn't been shown on this cluster.
- The ALB restriction has never been tested from outside.
