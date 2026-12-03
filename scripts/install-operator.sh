#!/usr/bin/env bash
set -euo pipefail
: "${KUBECTL:=kubectl}"
: "${HELM:=helm}"
command -v "$KUBECTL" >/dev/null
command -v "$HELM" >/dev/null
"$KUBECTL" get --raw=/readyz >/dev/null
"$HELM" repo add cnpg https://cloudnative-pg.github.io/charts --force-update
"$HELM" repo update cnpg
# An existing operator must be managed by its original release. Never install a second operator.
if "$KUBECTL" get crd clusters.postgresql.cnpg.io >/dev/null 2>&1; then
  echo 'CloudNativePG already exists. Reusing it; waiting for the cnpg-system operator.'
  if "$KUBECTL" -n cnpg-system get deployment/cnpg-cloudnative-pg >/dev/null 2>&1; then
    "$KUBECTL" -n cnpg-system rollout status deployment/cnpg-cloudnative-pg --timeout=300s
  elif "$KUBECTL" -n cnpg-system get deployment/cnpg-controller-manager >/dev/null 2>&1; then
    "$KUBECTL" -n cnpg-system rollout status deployment/cnpg-controller-manager --timeout=300s
  else
    echo 'Existing operator deployment was not recognized; inspect its installation.' >&2
    exit 1
  fi
else
  "$HELM" upgrade --install cnpg cnpg/cloudnative-pg --version 0.29.2 \
    --namespace cnpg-system --create-namespace --wait --timeout 5m
fi
# The plugin chart requires a working cert-manager. Do not replace an existing installation.
"$KUBECTL" get crd certificates.cert-manager.io >/dev/null || {
  echo 'cert-manager is required; install and verify it before continuing.' >&2
  exit 1
}
"$KUBECTL" -n cert-manager rollout status deployment/cert-manager --timeout=300s
"$KUBECTL" -n cert-manager rollout status deployment/cert-manager-webhook --timeout=300s
if "$KUBECTL" -n cnpg-system get deployment/barman-cloud >/dev/null 2>&1; then
  "$KUBECTL" -n cnpg-system rollout status deployment/barman-cloud --timeout=300s
elif "$KUBECTL" -n cnpg-system get deployment/plugin-barman-cloud >/dev/null 2>&1; then
  "$KUBECTL" -n cnpg-system rollout status deployment/plugin-barman-cloud --timeout=300s
else
  "$HELM" upgrade --install plugin-barman-cloud cnpg/plugin-barman-cloud --version 0.9.0 \
    --namespace cnpg-system --wait --timeout 5m
fi
