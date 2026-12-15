#!/usr/bin/env bash
# Stop the developer's pod: delete the Sandbox, which deletes the pod and the claim. Rex saves its
# sessions and the pod copies the state to S3 Files before it exits; the volume and every file on it
# stay. start.sh brings the same sessions back in a new pod.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_namespace
start=$(date +%s)
kc -n "$NAMESPACE" delete sandbox "$SANDBOX" --ignore-not-found --wait=true --timeout=300s
kc -n "$NAMESPACE" wait "pod/$SANDBOX" --for=delete --timeout=300s 2>/dev/null || true
kc_present pod "$SANDBOX" -n "$NAMESPACE" && die "pod $SANDBOX is still there"
phase="$(kc get pv "$PV" --ignore-not-found -o jsonpath='{.status.phase}')" || die "could not read volume $PV"
echo "  Sandbox $SANDBOX and its pod are gone after $(( $(date +%s) - start )) s; volume $PV is ${phase:-absent}"
