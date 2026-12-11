#!/usr/bin/env bash
# Start the developer's pod: create the Sandbox on the developer's volume and wait until Rex and sshd
# answer. The workspace and the saved Rex state come back from S3 Files. Needs setup.sh to have run.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_namespace
IMAGE="${IMAGE:-$(state_get IMAGE)}"; [[ -n "$IMAGE" ]] || die "no image recorded; run setup.sh first"

if kc_present sandbox "$SANDBOX" -n "$NAMESPACE"; then
  echo "  Sandbox $SANDBOX exists; stop.sh deletes it"
  exit 0
fi
phase="$(kc get pv "$PV" -o jsonpath='{.status.phase}')" || die "could not read volume $PV; run setup.sh first"
# After a stop the claim is gone and the volume is Released, still pointing at the old claim's uid.
# Clearing that uid (not the name or namespace) lets the new claim of the same name bind.
if [[ "$phase" == Released ]]; then
  kc patch pv "$PV" --type=json -p '[{"op":"remove","path":"/spec/claimRef/uid"}]' >/dev/null
  echo "  volume $PV was Released; cleared the uid of its claimRef"
fi
start=$(date +%s.%N)
render "$SAMPLE_DIR/deploy/sandbox.yaml" | kc create -f -
kc -n "$NAMESPACE" wait "sandbox/$SANDBOX" --for=condition=Ready --timeout=900s >/dev/null
kc -n "$NAMESPACE" wait "pod/$SANDBOX" --for=condition=Ready --timeout=900s >/dev/null
printf '  pod %s Ready %.0f s after the Sandbox was created, on node %s\n' "$SANDBOX" \
  "$(awk -v a="$(date +%s.%N)" -v b="$start" 'BEGIN{print a-b}')" \
  "$(kc -n "$NAMESPACE" get pod "$SANDBOX" -o jsonpath='{.spec.nodeName}')"
kc -n "$NAMESPACE" logs "$SANDBOX" -c rex | grep '^\[rex-pod' || true
