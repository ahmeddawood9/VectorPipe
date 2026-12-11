# Runbooks

Step-by-step procedures for running the environment, as opposed to the build log in [`../steps/`](../steps/).

| Runbook | What it covers |
|---|---|
| [session-b.md](session-b.md) | Building the AWS layers, installing the load balancer controller and Argo CD, deploying the app behind an ALB, and tearing it all down with the ALB removed first |
| [session-cd.md](session-cd.md) | Sessions C and D: KEDA and Karpenter autoscaling, Prometheus and Grafana, the dead-letter alarm, the demos, and a teardown that removes the ALB and Karpenter's nodes before the cluster |
