#!/usr/bin/env bash
# Stop the developer's pod: uninstall the developer's release, which deletes the Sandbox, the pod, the
# claim and the volume object. Rex saves its sessions and the pod copies the state to S3 Files before
# it exits; every file on S3 Files stays (Retain). start.sh installs the release again and the same
# sessions come back in a new pod.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_env
require_helm4
[[ -n "${ACCOUNT_ID:-}" ]] || preflight >/dev/null
require_namespace
release_present "$DEVELOPER" || { echo "  release $DEVELOPER is not installed"; exit 0; }
volume_ok || true
start=$(date +%s)
hm uninstall "$DEVELOPER" --wait --timeout 5m
kc_present pod "$SANDBOX" -n "$NAMESPACE" && die "pod $SANDBOX is still there"
kc_present pv "$PV" && die "volume $PV is still there"
echo "  release $DEVELOPER, its pod and its volume object are gone after $(( $(date +%s) - start )) s; the files on S3 Files stay"
