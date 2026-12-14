#!/usr/bin/env bash
# Step 24 (optional): a session as a Sandbox, one object that owns the pod and the claim of the volume.
#   ./scripts/sandbox.sh up   <session id>     # the volume, then the Sandbox, then wait for the pod to be Ready
#   ./scripts/sandbox.sh down <session id>     # delete the Sandbox; the volume and its files stay
# Safe to run again. It needs setup.sh to have run first, and agent-sandbox on the cluster.
# Set SANDBOX_TTL (seconds, default 7200) to change when the Sandbox expires.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env
[[ $# == 2 && ( "$1" == up || "$1" == down ) ]] || die "usage: sandbox.sh up|down <session id>"
action="$1" sid="$2"
AGENT_SANDBOX_VERSION=v1.0.10   # the version this step was run with
preflight
[[ "$(ns_label "$NAMESPACE")" == "$SAMPLE" ]] || die "namespace $NAMESPACE is not this sample's; run setup.sh first"
# agent-sandbox is a shared install: read, never changed.
kc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1 ||
  die "agent-sandbox is not installed on $CLUSTER_NAME. This sample does not install a shared controller. Install it once, then run this again:
  kubectl --context $KUBE_CONTEXT apply -f https://github.com/kubernetes-sigs/agent-sandbox/releases/download/$AGENT_SANDBOX_VERSION/sandbox-with-extensions.yaml"
ver="$(kc -n agent-sandbox-system get deployment agent-sandbox-controller \
  -o jsonpath='{.spec.template.spec.containers[0].image}')" || die "could not read the agent-sandbox controller"
echo "  agent-sandbox controller ${ver##*/} (read, not changed)"
name="strands-stash-$sid"; pv="strands-stash-$NAMESPACE-$sid"

if [[ "$action" == down ]]; then
  kc -n "$NAMESPACE" delete sandbox "$name" --ignore-not-found --wait=true --timeout=300s
  kc -n "$NAMESPACE" wait "pod/$name" --for=delete --timeout=300s 2>/dev/null || true
  kc_present pod "$name" -n "$NAMESPACE" && die "pod $name is still there"
  phase="$(kc get pv "$pv" --ignore-not-found -o jsonpath='{.status.phase}')" || die "could not read the phase of volume $pv"
  echo "  Sandbox $name is gone; volume $pv is ${phase:-absent}"
  exit 0
fi

IMAGE="$(state_get IMAGE)"; [[ -n "$IMAGE" ]] || die "no image recorded; run setup.sh first"
s3f_session "$sid" sandbox-volume.yaml
# After a Sandbox is deleted its claim goes and the volume is Released, still pointing at the old claim's uid.
# Clearing that uid (not the name or namespace) lets the next claim of the same name bind.
phase="$(kc get pv "$pv" -o jsonpath='{.status.phase}')" || die "could not read the phase of volume $pv"
if [[ "$phase" == Released ]]; then
  kc patch pv "$pv" --type=json -p '[{"op":"remove","path":"/spec/claimRef/uid"}]' >/dev/null
  echo "  volume $pv was Released; cleared the uid of its claimRef"
fi
EXPIRES="$(date -u -d "+${SANDBOX_TTL:-7200} seconds" +%Y-%m-%dT%H:%M:%SZ)"   # GNU date
# shortcut: an existing Sandbox is reused as it is, not compared with the image or expiry above; delete it with "down" to change them.
if kc_present sandbox "$name" -n "$NAMESPACE"; then
  echo "  Sandbox $name exists"
else
  start=$(date +%s.%N)
  render "$SAMPLE_DIR/deploy/session-sandbox.yaml" | sed "s|<EXPIRES>|$EXPIRES|" | kc create -f -
  kc -n "$NAMESPACE" wait "sandbox/$name" --for=condition=Ready --timeout=600s
  kc -n "$NAMESPACE" wait "pod/$name" --for=condition=Ready --timeout=600s
  printf '  Sandbox %s: pod Ready after %.1f s\n' "$name" "$(awk -v a="$(date +%s.%N)" -v b="$start" 'BEGIN{print a-b}')"
fi
