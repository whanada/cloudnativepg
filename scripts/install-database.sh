#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${KUBECTL:=kubectl}"
command -v "$KUBECTL" >/dev/null
"$KUBECTL" get --raw=/readyz >/dev/null
"$KUBECTL" get storageclass local-path >/dev/null
if "$KUBECTL" -n cnpg-system get deployment/plugin-barman-cloud >/dev/null 2>&1; then
  "$KUBECTL" -n cnpg-system rollout status deployment/plugin-barman-cloud --timeout=300s
else
  "$KUBECTL" -n cnpg-system rollout status deployment/barman-cloud --timeout=300s
fi
"$KUBECTL" create namespace pg-portfolio --dry-run=client -o yaml | "$KUBECTL" apply -f -
# The secret is provisioned separately; never put credentials into Git or shell history.
"$KUBECTL" -n pg-portfolio get secret pg-portfolio-backup-s3 >/dev/null || {
  echo 'Missing pg-portfolio-backup-s3 Secret; provision scoped S3 credentials securely.' >&2
  exit 1
}
"$KUBECTL" -n pg-portfolio get secret pgscv-role >/dev/null || {
  echo 'Missing pgscv-role Secret.' >&2
  exit 1
}
"$KUBECTL" apply -f kubernetes/backup.yaml
"$KUBECTL" apply -f kubernetes/cluster.yaml
"$KUBECTL" -n pg-portfolio wait --for=condition=Ready cluster/pg-portfolio --timeout=15m
