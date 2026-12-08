#!/usr/bin/env bash
# Lints and renders the chart with dummy values and checks the Ingress switch. Touches nothing on AWS.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

BASE=(--set image.repository=x --set image.tag=y --set aws.region=us-east-1
      --set aws.s3Bucket=b --set aws.sqsQueueUrl=q --set aws.sqsDlqUrl=d --set db.host=h)
ING=(--set ingress.enabled=true --set ingress.allowedCidr=1.2.3.4/32)

helm lint charts/vectorpipe "${BASE[@]}" >/dev/null
helm lint charts/vectorpipe "${BASE[@]}" "${ING[@]}" >/dev/null

off=$(helm template vp charts/vectorpipe "${BASE[@]}" | grep -c '^kind: Ingress' || true)
on=$(helm template vp charts/vectorpipe "${BASE[@]}" "${ING[@]}" | grep -c '^kind: Ingress' || true)
[[ "$off" == 0 ]] || { echo "FAIL: Ingress rendered while disabled"; exit 1; }
[[ "$on" == 1 ]] || { echo "FAIL: Ingress missing while enabled"; exit 1; }

if helm template vp charts/vectorpipe "${BASE[@]}" --set ingress.enabled=true >/dev/null 2>&1; then
  echo "FAIL: Ingress enabled without a CIDR should be refused"; exit 1
fi
# KEDA: ScaledObject only when enabled, and then the worker Deployment must not set replicas.
count() { helm template vp charts/vectorpipe "${BASE[@]}" "$@" | grep -c "^kind: $KIND" || true; }
KIND=ScaledObject
[[ "$(count)" == 0 ]] || { echo "FAIL: ScaledObject rendered while keda is disabled"; exit 1; }
[[ "$(count --set keda.enabled=true)" == 1 ]] || { echo "FAIL: ScaledObject missing while keda is enabled"; exit 1; }
if helm template vp charts/vectorpipe "${BASE[@]}" --set keda.enabled=true \
     --show-only templates/worker-deployment.yaml | grep -q '^  replicas:'; then
  echo "FAIL: worker sets replicas while keda is enabled"; exit 1
fi

# Metrics: one PodMonitor each for the API and the worker, only when enabled.
KIND=PodMonitor
[[ "$(count)" == 0 ]] || { echo "FAIL: PodMonitor rendered while metrics is disabled"; exit 1; }
[[ "$(count --set metrics.enabled=true)" == 2 ]] || { echo "FAIL: expected 2 PodMonitors while metrics is enabled"; exit 1; }
helm lint charts/vectorpipe "${BASE[@]}" "${ING[@]}" --set keda.enabled=true --set metrics.enabled=true >/dev/null

echo "chart ok"
