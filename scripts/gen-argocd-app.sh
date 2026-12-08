#!/usr/bin/env bash
# Generates k8s/argocd/application.yaml (git-ignored: contains account-specific values).
# Usage: scripts/gen-argocd-app.sh <image-tag> <your.ip/32>
# Optional environment:
#   TARGET_REVISION=<branch>   git revision Argo CD syncs (default: main)
#   KEDA=true                  scale the worker with KEDA (default: false)
#   METRICS=true               create the PodMonitors for Prometheus (default: false)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
rm -f k8s/argocd/application.yaml   # a failed run must leave NO file behind (it would deploy stale values)

TAG="${1:?usage: scripts/gen-argocd-app.sh <image-tag> <your.ip/32>  (missing image tag)}"
CIDR="${2:?usage: scripts/gen-argocd-app.sh <image-tag> <your.ip/32>  (missing your ip/32)}"
if ! [[ "$CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ ]]; then
  echo "ERROR: '$CIDR' is not a single IPv4 address in /32 form (expected e.g. 203.0.113.7/32)" >&2
  exit 1
fi

REV="${TARGET_REVISION:-main}"
KEDA="${KEDA:-false}"
METRICS="${METRICS:-false}"
if ! [[ "$REV" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "ERROR: TARGET_REVISION '$REV' is not a valid branch name" >&2
  exit 1
fi
for v in KEDA METRICS; do
  if [[ "${!v}" != true && "${!v}" != false ]]; then
    echo "ERROR: $v must be true or false (got '${!v}')" >&2
    exit 1
  fi
done

repo=$(terraform -chdir=terraform output -raw ecr_repository_url)
region=$(terraform -chdir=terraform output -raw region)
bucket=$(terraform -chdir=terraform output -raw s3_bucket)
q=$(terraform -chdir=terraform output -raw sqs_queue_url)
dlq=$(terraform -chdir=terraform output -raw sqs_dlq_url)
dbh=$(terraform -chdir=terraform/data output -raw db_endpoint)
dbp=$(terraform -chdir=terraform/data output -raw db_port)
dbn=$(terraform -chdir=terraform/data output -raw db_name)
mkdir -p k8s/argocd
cat > k8s/argocd/application.yaml <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: vectorpipe
  namespace: argocd
  finalizers: [resources-finalizer.argocd.argoproj.io]   # deleting the app deletes its resources (and the ALB)
spec:
  project: default
  source:
    repoURL: https://github.com/ahmeddawood9/VectorPipe.git
    targetRevision: ${REV}
    path: charts/vectorpipe
    helm:
      valuesObject:
        image: {repository: "${repo}", tag: "${TAG}"}
        aws: {region: "${region}", s3Bucket: "${bucket}", sqsQueueUrl: "${q}", sqsDlqUrl: "${dlq}"}
        db: {host: "${dbh}", port: "${dbp}", name: "${dbn}"}
        ingress: {enabled: true, allowedCidr: "${CIDR}"}
        keda: {enabled: ${KEDA}}
        metrics: {enabled: ${METRICS}}
  destination: {server: https://kubernetes.default.svc, namespace: vectorpipe}
  # KEDA owns the worker's replica count; without this Argo CD would report it OutOfSync (and selfHeal would fight it).
  ignoreDifferences:
    - {group: apps, kind: Deployment, name: vectorpipe-worker, jsonPointers: [/spec/replicas]}
  syncPolicy:
    automated: {prune: true, selfHeal: true}
    syncOptions: [CreateNamespace=false, RespectIgnoreDifferences=true]
YAML
echo "wrote k8s/argocd/application.yaml (git-ignored). Check keys match charts/vectorpipe/values.yaml."
