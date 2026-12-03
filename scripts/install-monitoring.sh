#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${KUBECTL:=kubectl}"
"$KUBECTL" get --raw=/readyz >/dev/null
"$KUBECTL" -n pg-portfolio get secret thanos-s3 >/dev/null
"$KUBECTL" -n pg-portfolio get secret pgscv-role >/dev/null
"$KUBECTL" apply -f kubernetes/monitoring/cnpg-podmonitor.yaml
"$KUBECTL" apply -f kubernetes/monitoring/stack.yaml
