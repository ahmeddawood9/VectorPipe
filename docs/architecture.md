# VectorPipe: architecture and reference

The detailed companion to the [README](../README.md): how it works, how it's built, and how to run it.

**Contents:** [Screenshots](#screenshots) · [Architecture](#architecture) · [Document flow](#how-a-document-flows) · [Tech stack](#tech-stack) · [Run locally](#quick-start-local) · [Infrastructure](#infrastructure) · [Build history](#how-it-was-built) · [Limits](#honest-limits) · [Future work](#future-work)

---

## Screenshots

![Rest of the Grafana dashboard: throughput, pod CPU and memory, job duration p95, dead-letter queue at 0](img/grafana-load-2.png)
<sub>Rest of the Grafana dashboard during the burst: throughput, pod resources, job duration p95, dead-letter queue at 0.</sub>

![Argo CD application tree, all Synced and Healthy](img/argocd-tree.png)
<sub>Session B: Argo CD managing the chart from Git, everything Synced and Healthy.</sub>

## Architecture

```mermaid
flowchart LR
    subgraph AWS[AWS · us-east-1]
      subgraph VPC[VPC · 2 AZs]
        ALB[Application<br/>Load Balancer]
        subgraph EKS[EKS cluster · private subnets]
          API[API pods ×2]
          WRK[Worker pods<br/>0–10]
          LBC[LB Controller]
          ARGO[Argo CD]
          KEDA[KEDA]
          KARP[Karpenter]
          PROM[Prometheus + Grafana]
          ESO[External Secrets]
        end
        RDS[(RDS Postgres)]
      end
      S3[(S3 documents)]
      SQS[[SQS jobs]]
      DLQ[[Dead-letter queue]]
      SM[Secrets Manager]
      ECR[ECR images]
      CW[CloudWatch alarm] --> SNS[SNS email]
    end

    You([Client<br/>one allowed IP]) -->|HTTP :80| ALB
    ALB --> API
    API --> S3
    API -->|SendMessage| SQS
    SQS -->|ReceiveMessage| WRK
    SQS -->|after 3 receives| DLQ
    DLQ -.not empty.-> CW
    WRK --> S3
    API --> RDS
    WRK --> RDS

    LBC -.creates from Ingress.-> ALB
    KEDA -.reads queue depth.-> SQS
    KEDA -.scales.-> WRK
    KARP -.adds / removes nodes.-> EKS
    PROM -.scrapes.-> WRK
    ESO -.DB password.-> SM

    GH[GitHub] -->|CI via OIDC| ECR
    GH -->|chart| ARGO
```

**Three ideas hold it together:**

| | |
|---|---|
| **No stored credentials** | CI assumes an AWS role through GitHub OIDC. Each pod gets its own IAM role through EKS Pod Identity. The DB password is created by RDS in Secrets Manager and pulled in at runtime by External Secrets. There is no AWS key or password in Git, in images, or in Helm values. |
| **Git is the source of truth** | Argo CD keeps the cluster matching the chart on `main`. Manual changes get reverted; merged changes get applied. |
| **Everything is disposable** | Five Terraform layers with separate state. The expensive ones (network, data, EKS, workloads) are built for a session and destroyed the same day, so the project costs pennies when idle. |

---

## How a document flows

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant A as API
    participant S as S3
    participant D as Postgres
    participant Q as SQS
    participant W as Worker

    C->>A: POST /documents (file)
    A->>S: store raw file
    A->>D: insert row (PENDING)
    A->>Q: enqueue job
    A-->>C: 202 {id, status_url}
    W->>Q: long-poll
    Q-->>W: job (invisible for 60 s)
    W->>D: atomic claim → PROCESSING
    W->>S: read raw, write result
    W->>D: COMPLETED
    W->>Q: delete message (only now)
```

```mermaid
stateDiagram-v2
    direction LR
    [*] --> PENDING: upload accepted
    PENDING --> PROCESSING: worker claims (atomic UPDATE)
    PROCESSING --> COMPLETED: success, message deleted
    PROCESSING --> PENDING: failure, retried after backoff
    PROCESSING --> PROCESSING: worker crashed, reclaimed after timeout
    PROCESSING --> FAILED: final attempt fails, message to DLQ
    COMPLETED --> [*]
    FAILED --> [*]
```

**Why it stays correct under failure:**

- **At-least-once delivery, idempotent processing.** The message is deleted only after the row is `COMPLETED`, so a crash never loses a job.
- **Atomic claim.** `PENDING/FAILED → PROCESSING` is one conditional `UPDATE`. Of N racing workers, exactly one wins.
- **Crashed workers.** The message becomes visible again after the visibility timeout; a row stuck in `PROCESSING` is treated as abandoned and reclaimed.
- **Poison messages.** After 3 receives SQS moves the message to the DLQ, the row becomes `FAILED`, and a CloudWatch alarm emails me.
- **Consistent submission.** If the DB insert or enqueue fails after upload, the object and row are removed and the API returns `503`.

---

## Tech stack

| Layer | Tools | Why it's here |
|---|---|---|
| **App** | Python 3.12, FastAPI, SQLAlchemy, Alembic, Pydantic | API returns fast; workers do slow work; migrations are versioned |
| **Messaging & storage** | SQS + DLQ, S3, RDS Postgres | Durable queue with retries, cheap file storage, managed database |
| **Infrastructure as code** | Terraform (5 layers, S3 remote state with native locking) | Rebuild or destroy the stack in minutes; small blast radius per layer |
| **Compute** | EKS, managed node group, Karpenter | Managed Kubernetes; nodes added only when pods need them |
| **Delivery** | Docker, ECR, GitHub Actions + OIDC, Helm, Argo CD | One image, three commands; push-to-deploy with no stored keys |
| **Networking** | VPC (2 AZs), AWS Load Balancer Controller, ALB | Only the ALB faces the internet, locked to one IP |
| **Security** | EKS Pod Identity, External Secrets, Secrets Manager, least-privilege IAM | Each pod gets only the AWS access it needs |
| **Scaling** | KEDA (SQS scaler), Karpenter | Workers scale on queue depth, nodes scale on pending pods |
| **Observability** | Prometheus, Grafana, CloudWatch alarm, SNS | Dashboards for queue, workers, nodes; email when jobs dead-letter |
| **Testing** | pytest (175 tests), moto | Full suite runs offline, including S3/SQS behaviour |

<details>
<summary><b>Pinned versions</b></summary>

| Component | Version |
|---|---|
| Kubernetes | 1.37 (sessions A, B) · 1.36 (sessions C, D, inside KEDA's and Argo CD's tested range) |
| AWS Load Balancer Controller | chart 3.6.0 |
| Argo CD | chart 10.10.2 (app v3.5.4) |
| KEDA | 2.21.1 |
| Karpenter | 1.15.3 |
| kube-prometheus-stack | chart 94.5.0 |

</details>

---

## Quick start (local)

Runs entirely on your machine. No AWS account needed.

```bash
docker compose up --build          # Postgres, API (migrations on boot) and two workers
```

Open **http://localhost:8000/** for the live dashboard or **/docs** for the OpenAPI UI. Then:

```bash
curl -F "file=@report.pdf" http://localhost:8000/documents
# 202 {"id":"6b0e…","status":"PENDING","status_url":"/documents/6b0e…"}

curl http://localhost:8000/documents/<id>          # PENDING → PROCESSING → COMPLETED
curl http://localhost:8000/documents/<id>/result   # the result JSON, once COMPLETED
```

Scale workers with `docker compose up --scale worker=4`. Postgres is published on host port `5433`.

<details>
<summary><b>Run without Docker</b></summary>

```bash
python3.12 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env                # set DATABASE_URL

sudo -u postgres psql -c "CREATE USER vectorpipe WITH PASSWORD 'vectorpipe';"
sudo -u postgres psql -c "CREATE DATABASE vectorpipe OWNER vectorpipe;"
# DATABASE_URL=postgresql://vectorpipe:vectorpipe@localhost:5432/vectorpipe

alembic upgrade head
python -m app.api                                   # terminal 1
python -m app.worker                                # terminal 2
WORKER_METRICS_PORT=9102 python -m app.worker       # optional second worker
```

`Ctrl-C` / `SIGTERM` finishes the current job, then exits. A second signal exits immediately.

</details>

<details>
<summary><b>Configuration</b></summary>

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | *(required)* | PostgreSQL URL (`postgresql://` maps to psycopg 3) |
| `LOCAL_STORAGE_ROOT` | `./storage` | Local object storage (`raw/`, `processed/`) and queue (`queue/`) |
| `PROCESSING_DELAY_SECONDS` | `3` | Simulated processing time per document |
| `LOG_LEVEL` | `INFO` | `DEBUG` / `INFO` / `WARNING` / `ERROR` |
| `QUEUE_POLL_INTERVAL_SECONDS` | `0.5` | How often a long-polling consumer re-checks the queue |
| `QUEUE_VISIBILITY_TIMEOUT_SECONDS` | `60` | In-flight time before an unacknowledged message is redelivered |
| `QUEUE_MAX_RECEIVE_COUNT` | `3` | Deliveries before a message is dead-lettered |
| `RETRY_BACKOFF_SECONDS` | `2` | First retry delay, doubles per attempt |
| `MAX_UPLOAD_BYTES` | `10485760` | Upload size limit |
| `API_HOST` / `API_PORT` | `127.0.0.1` / `8000` | API bind address |
| `WORKER_METRICS_PORT` | `9101` | Worker Prometheus endpoint (`0` disables) |
| `STORAGE_BACKEND` / `QUEUE_BACKEND` | `local` / `local` | `s3` and/or `sqs` to use AWS |
| `AWS_REGION`, `S3_BUCKET`, `SQS_QUEUE_URL`, `SQS_DLQ_URL` | – | Required for the matching AWS backend |
| `SIMULATE_FAILURE_RATE` | `0` | Dev aid: chance (0–1) that an attempt fails |

Keep `PROCESSING_DELAY_SECONDS` below `QUEUE_VISIBILITY_TIMEOUT_SECONDS`.

</details>

<details>
<summary><b>API reference</b></summary>

| Endpoint | |
|---|---|
| `POST /documents` | multipart upload → `202` |
| `GET /documents/{id}` | status, timestamps, object keys, attempts, error message |
| `GET /documents/{id}/result` | result JSON once `COMPLETED` |
| `GET /documents` | list / filter / paginate (used by the dashboard) |
| `GET /stats` | counts by status, queue depth |
| `GET /health` | `{"status":"ok"}` |
| `GET /metrics` | Prometheus: request count / latency / errors, documents by status, queue depth, failures |

Workers serve their own metrics (`vectorpipe_worker_*`) on `WORKER_METRICS_PORT`.

</details>

<details>
<summary><b>Tests</b></summary>

```bash
pytest                                                                   # 175 tests, SQLite + temp dirs, no external services
TEST_DATABASE_URL=postgresql://user:pw@localhost:5432/vectorpipe_test pytest   # same suite on PostgreSQL
```

The S3/SQS backends are tested against [moto](https://github.com/getmoto/moto), so no AWS account is needed. Coverage includes upload, status, invalid requests, queue visibility, redelivery, dead-lettering, concurrent workers, duplicates, graceful shutdown, migrations vs. models, and the full end-to-end flow. Moto doesn't enforce IAM, so permission gaps only show up on real AWS, which is why the AWS runs below exist.

</details>

---

## Infrastructure

```mermaid
flowchart LR
    B[bootstrap<br/>state bucket] --> F[foundation · permanent<br/>S3 · SQS+DLQ · ECR · IAM<br/>CI OIDC · alarm + SNS]
    F --> N[network<br/>VPC · subnets · NAT]
    N --> D[data<br/>RDS Postgres]
    N --> E[eks<br/>cluster · nodes · Karpenter IAM]
    D --> W[workloads<br/>Pod Identity roles]
    E --> W
    classDef perm fill:#163b4a,stroke:#2bb3c0,color:#fff
    classDef sess fill:#3a1630,stroke:#d6127e,color:#fff
    class B,F perm
    class N,D,E,W sess
```

<sub>Blue layers stay up permanently and cost pennies. Pink layers are built for a session and destroyed the same day, in reverse order.</sub>

| Layer | Resources | What it creates |
|---|---|---|
| `terraform/bootstrap/` | – | Hardened state bucket (versioning, encryption, TLS-only, `prevent_destroy`) |
| `terraform/` (foundation) | 19 | Documents bucket, jobs queue + DLQ, ECR repo, app IAM policies, `vectorpipe-dev` role, GitHub OIDC + `vectorpipe-ci` role, DLQ alarm + SNS topic |
| `terraform/network/` | 19 | VPC `10.0.0.0/16` in 2 AZs, public `/24`s and private `/20`s, one NAT, S3 gateway endpoint, LB and Karpenter discovery tags |
| `terraform/data/` | 10 | Private RDS Postgres with an RDS-managed password in Secrets Manager, SSM-only test client |
| `terraform/eks/` | 34 | EKS cluster, managed node group, add-ons, access entries, Karpenter controller and node roles |
| `terraform/workloads/` | 17 | Pod Identity roles for API, worker, External Secrets, LB Controller and KEDA; DB access from the cluster |

**Kubernetes side:** the Helm chart in [`charts/vectorpipe/`](../charts/vectorpipe/) (API, worker, migration hook, optional ALB Ingress, KEDA ScaledObject, PodMonitors), bootstrap manifests in [`k8s/bootstrap/`](../k8s/bootstrap/), Karpenter's NodeClass and NodePool in [`k8s/karpenter/`](../k8s/karpenter/), and the monitoring stack values and dashboard in [`k8s/monitoring/`](../k8s/monitoring/).

**Build it:** follow the runbooks, which list every command, the expected output and the teardown order:
[`docs/runbooks/session-b.md`](runbooks/session-b.md) (ALB + Argo CD) and [`docs/runbooks/session-cd.md`](runbooks/session-cd.md) (KEDA, Karpenter, monitoring).

> [!IMPORTANT]
> **Teardown order matters.** Delete the Argo CD Application first (its finalizer removes the Ingress, so the controller deletes the ALB), then the Karpenter NodePool and NodeClass (so its EC2 nodes and instance profile go), and only then destroy the Terraform layers in reverse. Resources created by controllers aren't in Terraform state, and if they're left behind they block the VPC destroy and keep billing.

> [!NOTE]
> **Cost:** roughly **$0.35–0.45 per hour** with the full stack running (EKS control plane, two nodes, NAT, RDS, ALB), estimated from AWS on-demand prices in us-east-1, not measured from the bill. The permanent foundation layer costs a few cents a month.

<details>
<summary><b>Running the app against AWS from your machine</b></summary>

Set `STORAGE_BACKEND=s3` and/or `QUEUE_BACKEND=sqs` plus the AWS variables. No keys go in `.env`; boto3 uses the ambient identity. To run as the Terraform-created `vectorpipe-dev` role:

```ini
# ~/.aws/config
[profile vectorpipe-dev]
role_arn       = <terraform output dev_role_arn>
source_profile = default
region         = us-east-1
```

Then set `AWS_PROFILE=vectorpipe-dev` in `.env`.

- The SQS queue needs a redrive policy to the DLQ, and its `maxReceiveCount` must equal `QUEUE_MAX_RECEIVE_COUNT` (startup fails without a policy and warns on a mismatch).
- Required IAM: S3 `Get/Put/DeleteObject` on the bucket; SQS `SendMessage` (API), `ReceiveMessage` / `DeleteMessage` / `ChangeMessageVisibility` (worker), and `GetQueueAttributes` on both queues for both roles.
- SQS can't detect stale receipt handles, so a delete after redelivery can succeed without removing the message. Processing stays correct because the claim is an atomic conditional update.

</details>

---

## How it was built

```mermaid
timeline
    title From laptop to autoscaling EKS
    Early Oct : Account safety and state bucket
              : S3 and SQS adapters, tested with moto
              : Foundation layer applied
    Oct 4–6   : CI with GitHub OIDC
              : VPC, private RDS, EKS
    Oct 9–10  : Session A · app on EKS with Pod Identity, External Secrets, Helm
    Nov 4     : Session B · ALB via LB Controller, GitOps with Argo CD
    Dec 6     : Sessions C and D · KEDA, Karpenter, Prometheus, Grafana, DLQ alarm
```

Every step is written up in [`docs/steps/`](README.md): what was built, the commands, the outputs, what broke and why. Highlights of things that went wrong and got fixed:

- **Grafana OOMKilled.** The pod's last state showed exit code 137 at a 256Mi limit; raised to 512Mi.
- **CI 403 on image push** after GitHub moved `ubuntu-latest` to a new Docker version that reads manifests back. Fixed with a scoped `ecr:BatchGetImage` grant. See [`docs/troubleshooting.md`](troubleshooting.md).
- **Node group launch failure:** the account's Free plan only allows certain instance types, so nodes moved to `m7i-flex.large` / `c7i-flex.large`.
- **RDS capacity error:** no Availability Zone had capacity for `db.t4g.micro`, so the database moved to `db.t3.micro`.

Tool-by-tool reasoning (what it does, why it's here, what breaks without it, what I'd change in production) is in [`docs/interview-notes.md`](interview-notes.md).

---

## Honest limits

This is a portfolio project run in short sessions, not a production service. What's deliberately simplified:

- **Embeddings are placeholders** (a deterministic fake vector), not a real model.
- **The app connects as the RDS admin user**, not a dedicated least-privilege DB user.
- **HTTP only, restricted to one IP.** No domain or TLS.
- **The EKS API endpoint is public**, restricted to one IP. Production would use a private endpoint behind a VPN or bastion.
- **One NAT gateway** to save cost; production would use one per AZ (`nat_per_az = true`).
- **The image tag is passed in** when the Argo CD Application is generated, not committed to Git.
- **No Karpenter interruption handling** (on-demand nodes only).
- **Worker requests are oversized:** workers used ~0.02 cores against a 500m request, and Karpenter scales on requests, so the burst bought nodes nobody needed.
- **Short Prometheus retention and no central logging:** a worker's logs disappear when KEDA removes its pod.

## Future work

- Right-size worker requests from the Prometheus data.
- Central logging (Loki or CloudWatch Logs) so logs survive scale-down.
- A short `preStop` delay on API pods, so the ALB stops sending traffic before a pod shuts down (the cause of the one failed request in the pod-kill test).
- A `preStop` drain hook for workers, as described in the docs.
- Dedicated DB user and a `/health/ready` check that tests the database.
- HTTPS with a domain and ACM, plus an Argo CD webhook for instant syncs.
- Real embeddings with pgvector.

---

<details>
<summary><b>Repository layout</b></summary>

```
app/api          FastAPI app, routes, middleware, dashboard (static/dashboard.html)
app/worker       processor (claim / process / ack), runner loop, fake embeddings
app/services     object_storage.py, queue.py, documents.py, stats.py
app/models       SQLAlchemy models         app/schemas    Pydantic schemas
app/db           engine / session          app/config     settings + logging
app/metrics      Prometheus metrics        migrations/    Alembic
tests/           pytest suite (175 tests)
terraform/       bootstrap, foundation, network, data, eks, workloads
charts/          Helm chart                k8s/           bootstrap, karpenter, monitoring
scripts/         gen-values.sh, gen-argocd-app.sh, check-chart.sh, load-test.sh
docs/            steps/ (build log), runbooks/, interview-notes.md, troubleshooting.md, img/
```

</details>
