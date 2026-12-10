#!/usr/bin/env bash
# Enqueues N small documents through the API, to make KEDA and Karpenter scale.
# Usage: scripts/load-test.sh <base-url> <count> [parallel]
#   e.g. scripts/load-test.sh http://<alb-hostname> 300
# Prints how many uploads were accepted (HTTP 202) and how many weren't. Sends no credentials.
set -euo pipefail

URL="${1:?usage: scripts/load-test.sh <base-url> <count> [parallel]  (missing base url)}"
N="${2:?usage: scripts/load-test.sh <base-url> <count> [parallel]  (missing count)}"
P="${3:-10}"
URL="${URL%/}"
if ! [[ "$URL" =~ ^https?://[^[:space:]]+$ ]]; then
  echo "ERROR: '$URL' is not an http(s) URL" >&2
  exit 1
fi
for v in N P; do
  if ! [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || (( ${!v} > 5000 )); then
    echo "ERROR: $v must be a whole number from 1 to 5000 (got '${!v}')" >&2
    exit 1
  fi
done

DOC=$(mktemp)
CODES=$(mktemp)
trap 'rm -f "$DOC" "$CODES"' EXIT
printf 'load test document for vectorpipe\n' > "$DOC"

start=$(date +%s)
seq "$N" | xargs -P "$P" -I{} \
  curl -s -o /dev/null -m 15 -w '%{http_code}\n' -F "file=@${DOC};filename=load-{}.txt" "$URL/documents" >> "$CODES" || true
took=$(( $(date +%s) - start ))

ok=$(grep -c '^202$' "$CODES" || true)
echo "sent $N in ${took}s: accepted (202) $ok, other $(( N - ok ))"
if (( ok < N )); then
  echo "non-202 responses by code:"
  grep -v '^202$' "$CODES" | sort | uniq -c
  exit 1
fi
