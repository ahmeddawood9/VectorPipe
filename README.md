<p align="center">
  <img src="docs/img/banner.svg" alt="VectorPipe: event-driven document pipeline on AWS EKS" width="100%">
</p>

<p align="center">
  <a href="https://github.com/ahmeddawood9/VectorPipe/actions/workflows/ci.yml"><img src="https://github.com/ahmeddawood9/VectorPipe/actions/workflows/ci.yml/badge.svg?branch=main" alt="CI"></a>
  <img src="https://img.shields.io/badge/AWS-EKS%20%7C%20SQS%20%7C%20S3%20%7C%20RDS-FF9900?logo=amazonwebservices&logoColor=white" alt="AWS">
  <img src="https://img.shields.io/badge/Terraform-7B42BC?logo=terraform&logoColor=white" alt="Terraform">
  <img src="https://img.shields.io/badge/Argo%20CD-EF7B4D?logo=argo&logoColor=white" alt="Argo CD">
  <img src="https://img.shields.io/badge/FastAPI-009688?logo=fastapi&logoColor=white" alt="FastAPI">
  <img src="https://img.shields.io/badge/tests-175%20passing-2ea44f" alt="175 tests">
</p>

**A FastAPI API and SQS workers on AWS EKS that scale from zero on queue depth.** Built with layered Terraform, deployed through Git with Argo CD, monitored with Prometheus and Grafana, and run with no stored credentials.

## What it proved on real AWS

| | Result |
|---|---|
| ⚡ **Autoscaling** | 300 jobs → workers **0 → 10** (KEDA), nodes **2 → 5** (Karpenter), **0 failures**, then back to idle |
| 🔁 **GitOps** | Manual change reverted by Argo CD in **~2 s**; Git change deployed with no `helm` command |
| 🛡️ **Resilience** | Pod killed under load: **119/120** requests served; crashed worker's job redelivered and completed |
| 🚨 **Alerting** | Bad job dead-lettered after 3 tries → CloudWatch alarm → **email** |

![Grafana during a 300-job burst](docs/img/grafana-load.png)
<sub>One full autoscaling cycle: queue spikes to 300, workers 0 → 10, nodes 2 → 5, everything returns to idle.</sub>

## Architecture

```mermaid
flowchart LR
    U([Client]) --> ALB[ALB]
    subgraph EKS[EKS]
      API[API ×2]
      W[Workers 0–10]
    end
    ALB --> API
    API --> S3[(S3)]
    API --> Q[[SQS]]
    Q --> W
    Q -->|3 failures| DLQ[[DLQ]] --> AL[Alarm → email]
    API --> DB[(Postgres)]
    W --> DB
    GH[GitHub] -->|Argo CD| EKS
    K[KEDA + Karpenter] -.scale.-> W
```

## Stack

**AWS** EKS · SQS · S3 · RDS · ALB · ECR · CloudWatch &nbsp;|&nbsp; **IaC** Terraform (5 layers) &nbsp;|&nbsp; **Delivery** GitHub Actions (OIDC) · Helm · Argo CD &nbsp;|&nbsp; **Scaling** KEDA · Karpenter &nbsp;|&nbsp; **Observability** Prometheus · Grafana &nbsp;|&nbsp; **Security** Pod Identity · External Secrets &nbsp;|&nbsp; **App** Python · FastAPI · Postgres

## Run it locally

```bash
docker compose up --build    # open http://localhost:8000
```

## Learn more

- [**Architecture and reference**](docs/architecture.md): diagrams, design decisions, config, infrastructure, limits
- [**Build log**](docs/README.md): every step, with commands, outputs and what broke
- [**Interview notes**](docs/interview-notes.md): why each tool is here and what I'd change in production

<p align="center"><sub>Built by <a href="https://github.com/ahmeddawood9">Ahmed Dawood</a> · <a href="https://www.linkedin.com/in/ahmed-dawood-a42aa8279">LinkedIn</a></sub></p>
