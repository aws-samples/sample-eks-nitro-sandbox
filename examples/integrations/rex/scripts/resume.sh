#!/usr/bin/env bash
# Resume the developer's pod: set the Sandbox's operatingMode back to Running and wait until Rex and
# sshd answer. The pod restores the Rex state from S3 Files before Rex starts, as after start.sh. Safe
# to run again and from cron: no prompt, one line per step with a time, exit 0 when the pod is Ready
# (already or now), non-zero otherwise.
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
  Running) echo "$(ts) Sandbox $SANDBOX is already running" ;;
  Suspended)
    start=$(date +%s)
    helm_set false || die "$(ts) could not set Sandbox $SANDBOX to Running"
    echo "$(ts) Sandbox $SANDBOX set to Running"
    ;;
esac
# The controller creates the pod again; a new node may first pull the image (Good to know).
for _ in $(seq 1 90); do kc_present pod "$SANDBOX" -n "$NAMESPACE" && break; sleep 10; done
kc_present pod "$SANDBOX" -n "$NAMESPACE" || die "$(ts) no pod $SANDBOX after 15 minutes"
kc -n "$NAMESPACE" wait "pod/$SANDBOX" --for=condition=Ready --timeout=900s >/dev/null ||
  die "$(ts) pod $SANDBOX is not Ready after 15 minutes"
node="$(kc -n "$NAMESPACE" get pod "$SANDBOX" -o jsonpath='{.spec.nodeName}')" && [[ -n "$node" ]] ||
  die "$(ts) could not read the node of pod $SANDBOX"
logs="$(kc -n "$NAMESPACE" logs "$SANDBOX" -c rex)" || die "$(ts) could not read the logs of pod $SANDBOX"
echo "$(ts) pod $SANDBOX is Ready${start:+ $(( $(date +%s) - start )) s after the Sandbox was set to Running}, on node $node"
grep '^\[rex-pod' <<<"$logs" | head -4 || true
