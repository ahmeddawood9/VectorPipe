# Runbook: Sessions C and D (autoscaling and monitoring)

How to build the environment with KEDA, Karpenter, Prometheus, Grafana and the dead-letter alarm, prove each one,
and tear it all down. It extends the [session B runbook](session-b.md): sections 1 to 5 there still apply, with the
changes listed here.

**Rules for the session**

- Nothing is applied or destroyed without an explicit go-ahead.
- Never print a secret value. Look at key names only.
- Argo CD and Grafana are reached with `kubectl port-forward` and nothing else.
- The foundation layer stays up between sessions (now including the SNS topic and the alarm); everything else bills
  by the hour.

## Pinned versions

| Component | Chart | App | Where |
|---|---|---|---|
| Kubernetes | | **1.36** | KEDA 2.21's tested range is 1.34 to 1.36, so this session runs on 1.36 (sessions A and B ran on 1.37) |
| AWS Load Balancer Controller | `eks/aws-load-balancer-controller` 3.6.0 | v3.6.0 | `kube-system` |
| Argo CD | `argo/argo-cd` 10.10.2 | v3.5.4 | `argocd` |
| External Secrets | `external-secrets/external-secrets` 2.12.0 | v2.12.0 | `external-secrets` |
| Karpenter | `oci://public.ecr.aws/karpenter/karpenter` **1.15.3** | 1.15.3 | `kube-system` |
| KEDA | `kedacore/keda` **2.21.1** | 2.21.1 | `keda` |
| kube-prometheus-stack | `prometheus-community/kube-prometheus-stack` **94.5.0** | operator v0.95.2 | `monitoring` |
| Node AMI | `al2023@v20261119` in `k8s/karpenter/ec2nodeclass.yaml` | | |

Karpenter's IAM policies (`terraform/eks/karpenter-policies/`) come from its own CloudFormation template at
v1.15.3, so bump the chart and the policies together.

## 0. Before spending anything

```bash
curl -4 -s https://checkip.amazonaws.com      # the EKS API and the ALB only accept this IP (IPv4)
aws sts get-caller-identity
git status                                    # clean, on wip/closeout
scripts/check-chart.sh                        # chart ok
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A \
  --query Quota.Value                         # 16 vCPU; 4 for the managed nodes + at most 8 for Karpenter
```

Argo CD syncs from git, and this work is only on a local branch, so push it to a temporary remote branch. A
branch other than the default doesn't count towards the contribution graph.

```bash
git push origin wip/closeout:build-temp
```

## 1. Foundation: the alarm (permanent)

`alert_email` goes in `terraform/terraform.tfvars` (git-ignored), never in a committed file.

```bash
cd terraform && terraform plan      # 3 to add: SNS topic, email subscription, DLQ alarm. Nothing else.
terraform apply
```

AWS emails a confirmation link. **Click it.** Until then the subscription is "PendingConfirmation" and nothing is
delivered:

```bash
aws sns list-subscriptions-by-topic --topic-arn $(aws sns list-topics --query \
  "Topics[?ends_with(TopicArn,':vectorpipe-alerts')].TopicArn" --output text) \
  --query 'Subscriptions[].SubscriptionArn'      # an ARN, not PendingConfirmation
```

## 2. The session layers (the clock starts)

| Layer | Plan | What's new |
|---|---|---|
| network | 19 to add | the private subnets carry `karpenter.sh/discovery=vectorpipe` |
| data | 10 to add | |
| eks | **34** to add, with `-var kubernetes_version=1.36` | 19 for Karpenter: node role + 4 attachments + access entry, controller role + 5 policies + 5 attachments, Pod Identity association, cluster security group tag |
| workloads | **17** to add | 3 for KEDA: role, read-only queue policy, Pod Identity association |

```bash
IP=$(curl -4 -s https://checkip.amazonaws.com)
cd terraform/eks && terraform plan -var kubernetes_version=1.36 -var my_ip_cidr=$IP/32 -out eks.tfplan
```

Stop if a count differs or anything is changed or destroyed. Then sections 2 to 5 of the session B runbook:
the cluster check, External Secrets and the bootstrap manifests, the load balancer controller, Argo CD.

## 3. Karpenter

```bash
helm install karpenter oci://public.ecr.aws/karpenter/karpenter --version 1.15.3 \
  -n kube-system -f k8s/karpenter/values.yaml
kubectl -n kube-system rollout status deploy/karpenter
kubectl -n kube-system logs deploy/karpenter | grep -iE "error|accessdenied" | head    # expect nothing

kubectl apply -f k8s/karpenter/ec2nodeclass.yaml
kubectl apply -f k8s/karpenter/nodepool.yaml
kubectl get ec2nodeclass default -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'; echo   # True
kubectl get nodepool default
```

The EC2NodeClass only becomes Ready when Karpenter has found the subnets and the security group by their tags,
resolved the AMI and created the instance profile. If it isn't Ready, `kubectl describe ec2nodeclass default`
says which one failed.

## 4. Prometheus and Grafana

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update
helm install kube-prometheus-stack prometheus-community/kube-prometheus-stack --version 94.5.0 \
  -n monitoring --create-namespace -f k8s/monitoring/values.yaml
kubectl -n monitoring get pods                       # operator, prometheus-0, grafana, kube-state-metrics, node-exporter x N
kubectl apply -k k8s/monitoring/                     # the dashboard ConfigMap
```

Grafana, only this way:

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
# user admin; copy the password without showing it:
kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d | wl-copy
```

Prometheus targets (`kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090`, then
Status > Targets): the vectorpipe API and worker PodMonitors and `keda-operator` should be up. Check the real
label names of `keda_scaler_metrics_value` here once; the dashboard filters on `scaledObject="vectorpipe-worker"`.

## 5. KEDA

```bash
helm repo add kedacore https://kedacore.github.io/charts && helm repo update
helm install keda kedacore/keda --version 2.21.1 -n keda --create-namespace -f k8s/keda/values.yaml
kubectl -n keda rollout status deploy/keda-operator
kubectl -n keda rollout status deploy/keda-operator-metrics-apiserver
```

KEDA comes after the monitoring stack on purpose: its values turn on a ServiceMonitor, and that kind only exists
once kube-prometheus-stack has installed the Prometheus Operator's CRDs. Installed the other way round, the KEDA
install fails on the missing kind.

## 6. Deploy the app

```bash
TAG=$(aws ecr describe-images --repository-name vectorpipe \
  --query 'sort_by(imageDetails,&imagePushedAt)[-1].imageTags[0]' --output text)
TARGET_REVISION=build-temp KEDA=true METRICS=true scripts/gen-argocd-app.sh $TAG $IP/32
kubectl apply -f k8s/argocd/application.yaml
kubectl -n argocd get application vectorpipe -w              # Synced / Healthy
kubectl -n vectorpipe get scaledobject,hpa                   # READY True, ACTIVE False while the queue is empty
kubectl -n vectorpipe get deploy vectorpipe-worker           # 0/0: KEDA scaled it to zero
curl -i http://$(kubectl -n vectorpipe get ingress -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')/health
```

If the ScaledObject isn't Ready, the cause is in `kubectl -n vectorpipe describe scaledobject vectorpipe-worker`
and the operator log. KEDA's docs describe the `aws` provider with IRSA; this setup relies on it also reading EKS
Pod Identity credentials. That is the first thing to check if it fails with no credentials or access denied.

## 7. Demos

Save every command and its output under `notes/session-cd/`.

**C1: scale out.** In one terminal, watch:

```bash
watch -n2 'kubectl -n vectorpipe get deploy vectorpipe-worker; kubectl get nodeclaims; kubectl get nodes'
```

In another:

```bash
ALB=$(kubectl -n vectorpipe get ingress -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')
scripts/load-test.sh http://$ALB 300
```

Expect: the queue jumps, KEDA raises the workers from 0 towards 10 (about one per 5 messages), the pods that
don't fit stay Pending, Karpenter creates a NodeClaim, and a new node is Ready a minute or two later. Note the time
of the first Pending pod, the NodeClaim, and the node's Ready.

**C2: scale in.** When the queue drains, KEDA waits `cooldownPeriod` (60 s) and scales the workers to 0. Karpenter
then sees an empty node and removes it after `consolidateAfter` (1 m). Time both.

**D1: dashboard.** Open the VectorPipe dashboard in Grafana during C1. Screenshots: queue depth at its peak, worker
replicas rising, the node count going up and back down.

**D2: the alarm.** Put one message on the jobs queue that the worker can't process. It's rejected three times and
SQS moves it to the dead-letter queue:

```bash
Q=$(terraform -chdir=terraform output -raw sqs_queue_url)
aws sqs send-message --queue-url $Q --message-body '{"poison": true}'
```

KEDA starts a worker for it. Then within a few minutes (SQS metrics arrive with a delay):

```bash
aws cloudwatch describe-alarms --alarm-names vectorpipe-dlq-not-empty --query 'MetricAlarms[0].StateValue'   # ALARM
```

The email should arrive. Then empty the dead-letter queue, after checking it holds only that one message:

```bash
DLQ=$(terraform -chdir=terraform output -raw sqs_dlq_url)
aws sqs get-queue-attributes --queue-url $DLQ --attribute-names ApproximateNumberOfMessages
aws sqs purge-queue --queue-url $DLQ
```

The alarm goes back to OK a few minutes later and an OK email follows.

## 8. Teardown

Order matters: the ALB and Karpenter's nodes are created by controllers, not Terraform, so they must be removed
while the controllers still run.

1. **The Application.** Its finalizer removes the Ingress (then the ALB), the ScaledObject and the workloads.

   ```bash
   kubectl delete application vectorpipe -n argocd
   aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName'          # empty
   aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupName'             # empty
   aws ec2 describe-security-groups --filters Name=tag-key,Values=elbv2.k8s.aws/cluster \
     --query 'SecurityGroups[].GroupId'                                                    # empty
   ```

2. **Karpenter's nodes.**

   ```bash
   kubectl delete nodepool --all
   kubectl get nodeclaims                                                                  # wait until empty
   aws ec2 describe-instances --filters Name=tag-key,Values=karpenter.sh/nodepool \
     Name=instance-state-name,Values=pending,running,stopping,stopped \
     --query 'Reservations[].Instances[].InstanceId'                                       # empty
   kubectl delete ec2nodeclass default        # lets Karpenter delete the instance profile it created
   ```

3. **The add-ons.** Namespace first (the External Secrets lesson from step 14), then the charts.

   ```bash
   kubectl delete namespace vectorpipe
   helm uninstall kube-prometheus-stack -n monitoring
   helm uninstall keda -n keda
   helm uninstall karpenter -n kube-system
   helm uninstall argocd -n argocd
   helm uninstall aws-load-balancer-controller -n kube-system
   helm uninstall external-secrets -n external-secrets
   ```

4. **The layers, in reverse:** workloads, eks, data, network, each from a saved destroy plan whose count is checked
   first (17, 34, 10, 19). eks needs `-var kubernetes_version=1.36 -var my_ip_cidr=<any valid /32>`. The foundation
   stays, with the SNS topic and the alarm.

5. **The temporary branch.** `git push origin --delete build-temp`

6. **Leak checks.** All empty: EKS clusters, RDS instances and this project's snapshots, NAT gateways, EC2 instances,
   Elastic IPs, EBS volumes, load balancers, target groups, non-default VPCs, network interfaces, non-default security
   groups, Secrets Manager, and what Karpenter creates outside Terraform:

   ```bash
   aws ec2 describe-launch-templates --filters Name=tag-key,Values=karpenter.k8s.aws/cluster \
     --query 'LaunchTemplates[].LaunchTemplateName'
   aws iam list-instance-profiles --query 'InstanceProfiles[?Roles[0].RoleName==`vectorpipe-karpenter-node`].InstanceProfileName'
   ```

   State counts (read from the state files in S3): network, data, eks and workloads are 0; the foundation is 19.
   Delete the generated `k8s/argocd/application.yaml` and `charts/vectorpipe/values-aws.yaml`.

## What bills while this is up

Everything from session B (the EKS control plane, two nodes, the NAT gateway with its Elastic IP, RDS, the ALB),
plus any nodes Karpenter launched. Prometheus and Grafana use no volumes. The SNS topic and the alarm stay
afterwards and cost cents a month.

## Known limits

- No Karpenter interruption handling: there is no interruption queue, because the nodes are on-demand only.
- Prometheus keeps 6 hours of data in an emptyDir, so the data is gone when its pod restarts.
- The worker has no preStop hook: when KEDA or Karpenter removes a worker mid-job, the job finishes within the
  120 s grace period or its message is redelivered after the visibility timeout.
