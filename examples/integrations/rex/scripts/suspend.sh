#!/usr/bin/env bash
# Suspend the developer's pod: helm upgrade with suspended=true, which sets the Sandbox's operatingMode to Suspended. The agent-sandbox
# controller deletes the pod; the Sandbox, the claim of the workspace and the volume stay. On SIGTERM
# Rex saves its sessions and the pod copies its state to S3 Files, as on stop.sh. resume.sh brings the
# pod back. Safe to run again and from cron: no prompt, one line per step with a time, exit 0 when the
# pod is suspended (already or now), non-zero otherwise.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
require_helm4
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_namespace
release_present "$DEVELOPER" || die "$(ts) release $DEVELOPER is not installed; start.sh installs it"
mode="$(sandbox_mode)"
case "$mode" in
  ABSENT) die "$(ts) no Sandbox $SANDBOX in $NAMESPACE; start.sh creates it" ;;
  Suspended) echo "$(ts) Sandbox $SANDBOX is already suspended" ;;
  Running)
    start=$(date +%s)
    helm_set true || die "$(ts) could not set Sandbox $SANDBOX to Suspended"
    echo "$(ts) Sandbox $SANDBOX set to Suspended"
    ;;
esac
# The pod goes away within its grace period (60 s) plus the controller's reaction; five minutes at most.
kc -n "$NAMESPACE" wait "pod/$SANDBOX" --for=delete --timeout=300s >/dev/null 2>&1 || true
kc_present pod "$SANDBOX" -n "$NAMESPACE" && die "$(ts) pod $SANDBOX is still there after five minutes"
pvc="$(kc -n "$NAMESPACE" get pvc "workspace-$SANDBOX" --ignore-not-found -o jsonpath='{.status.phase}')" ||
  die "could not read claim workspace-$SANDBOX"
pv="$(kc get pv "$PV" --ignore-not-found -o jsonpath='{.status.phase}')" || die "could not read volume $PV"
echo "$(ts) pod $SANDBOX is gone${start:+ after $(( $(date +%s) - start )) s}; Sandbox kept, claim workspace-$SANDBOX ${pvc:-absent}, volume $PV ${pv:-absent}"
