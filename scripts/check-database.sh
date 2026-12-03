#!/usr/bin/env bash
set -euo pipefail
: "${KUBECTL:=kubectl}"
ns=pg-portfolio
"$KUBECTL" get --raw=/readyz >/dev/null
"$KUBECTL" -n "$ns" wait --for=condition=Ready cluster/pg-portfolio --timeout=60s
"$KUBECTL" -n "$ns" get cluster pg-portfolio -o json | python3 -c '
import json, sys
x=json.load(sys.stdin); s=x.get("status", {})
ready=s.get("readyInstances")
assert ready == 3, f"expected 3 ready instances, got {ready}"
print("CloudNativePG: three ready instances")'
"$KUBECTL" -n "$ns" get pvc -l cnpg.io/cluster=pg-portfolio -o json | python3 -c '
import json, sys
x=json.load(sys.stdin)["items"]
assert len(x)==6, f"expected 6 PVCs, got {len(x)}"
assert all(i["status"]["phase"]=="Bound" for i in x), "one or more PVCs are not Bound"
print("Storage: six bound database PVCs")'
"$KUBECTL" -n "$ns" get backups -o wide
printf '%s\n' 'Inspect backup completion, WAL archive status and perform a PITR drill; this script does not prove recoverability.'
