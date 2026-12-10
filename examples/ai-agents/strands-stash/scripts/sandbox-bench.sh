#!/usr/bin/env bash
# Step 24: time create -> pod Ready for a plain pod and for a Sandbox, with the same client for both
# (kubectl get, polled every 0.5 s). Each run deletes what it made, so the next one starts again.
#   ./scripts/sandbox-bench.sh [runs]     # default 5. Needs session-b (session.sh) and sbx-a (sandbox.sh up).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/s3files.sh"
load_env
preflight >/dev/null
IMAGE="$(state_get IMAGE)"; [[ -n "$IMAGE" ]] || die "no image recorded; run setup.sh first"
for v in session-b sbx-a; do kc_present pv "strands-stash-$NAMESPACE-$v" || die "volume for $v is missing; see step 24"; done
now() { date +%s.%N; }
# ready <pod> <start>: seconds until the pod is Ready, and the age of its node.
ready() {
  local node r i
  for i in $(seq 1 600); do
    r="$(kc -n "$NAMESPACE" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" || r=""
    if [[ "$r" == True ]]; then
      node="$(kc -n "$NAMESPACE" get pod "$1" -o jsonpath='{.spec.nodeName}')"
      awk -v a="$(now)" -v b="$2" -v n="$(( $(date +%s) - $(date -u -d "$(kc get node "$node" -o jsonpath='{.metadata.creationTimestamp}')" +%s) ))" \
        'BEGIN{printf "%.1f s (node %d s old)", a-b, n}'
      return
    fi
    sleep 0.5
  done
  printf 'not Ready after 300 s'
}
for n in $(seq 1 "${1:-5}"); do
  SESSION=session-b; t=$(now)
  render "$SAMPLE_DIR/deploy/session-pod.yaml" | kc create -f - >/dev/null
  plain="$(ready strands-stash-session-b "$t")"
  kc -n "$NAMESPACE" delete pod strands-stash-session-b --wait=true >/dev/null
  SESSION=sbx-a
  # A volume released by the last Sandbox still names that claim's uid; clear it so the next claim binds.
  phase="$(kc get pv "strands-stash-$NAMESPACE-sbx-a" -o jsonpath='{.status.phase}')" || die "could not read the volume of sbx-a"
  [[ "$phase" != Released ]] ||
    kc patch pv "strands-stash-$NAMESPACE-sbx-a" --type=json -p '[{"op":"remove","path":"/spec/claimRef/uid"}]' >/dev/null
  t=$(now)
  render "$SAMPLE_DIR/deploy/session-sandbox.yaml" | sed "s|<EXPIRES>|$(date -u -d '+2 hours' +%Y-%m-%dT%H:%M:%SZ)|" | kc create -f - >/dev/null
  sbx="$(ready strands-stash-sbx-a "$t")"
  kc -n "$NAMESPACE" delete sandbox strands-stash-sbx-a --wait=true >/dev/null
  kc -n "$NAMESPACE" wait pod/strands-stash-sbx-a --for=delete --timeout=120s >/dev/null 2>&1 || true
  echo "run $n: plain pod $plain, Sandbox $sbx"
done
